pipeline {
    // Configure a Linux agent with Docker, AWS CLI v2, curl, zip, and Python 3.
    // AWS access should come from an EC2 instance profile or Jenkins credential
    // integration; never commit access keys to this repository.
    agent { label 'docker-aws' }

    options {
        timestamps()
        disableConcurrentBuilds()
        buildDiscarder(logRotator(numToKeepStr: '10'))
    }

    parameters {
        string(name: 'AWS_REGION', defaultValue: 'ap-south-2', description: 'AWS region')
        string(name: 'AWS_ACCOUNT_ID', defaultValue: '', description: 'AWS account ID')
        string(name: 'EB_APPLICATION', defaultValue: 'DocSensei', description: 'Elastic Beanstalk application')
        string(name: 'EB_ENV_BLUE', defaultValue: 'DocSensei-blue', description: 'Blue environment name')
        string(name: 'EB_ENV_GREEN', defaultValue: 'DocSensei-green', description: 'Green environment name')
        string(name: 'EB_PRODUCTION_CNAME', defaultValue: '', description: 'Stable production Beanstalk CNAME used by GoDaddy www record')
        booleanParam(name: 'PROMOTE_AFTER_HEALTH_CHECK', defaultValue: false, description: 'Promote after health checks; approval is required before swap and before pausing the former production environment')
    }

    environment {
        ECR_REPOSITORY = 'docsensei'
        IMAGE_TAG = "build-${env.BUILD_NUMBER}-${env.GIT_COMMIT ?: 'local'}"
        AWS_ACCESS_KEY_ID = credentials('docsensei-aws-access-key-id')
        AWS_SECRET_ACCESS_KEY = credentials('docsensei-aws-secret-access-key')
        
    }

    stages {
        stage('Preflight') {
            steps {
                sh '''
                    set -eu
                    test -n "$AWS_ACCOUNT_ID"
                    test -n "$EB_PRODUCTION_CNAME"
                    aws sts get-caller-identity --query Account --output text | grep -Fx "$AWS_ACCOUNT_ID"
                    docker info >/dev/null
                    python3 --version
                '''
            }
        }

        stage('Build image') {
            steps {
                sh '''
                    set -eu
                    docker build --platform linux/amd64 \
                      --tag "$AWS_ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com/$ECR_REPOSITORY:$IMAGE_TAG" .
                '''
            }
        }

        stage('Container smoke check') {
            steps {
                sh '''
                    set -eu
                    IMAGE="$AWS_ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com/$ECR_REPOSITORY:$IMAGE_TAG"
                    NAME="docsensei-smoke-$BUILD_NUMBER"
                    cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
                    trap cleanup EXIT
                    docker run --detach --name "$NAME" \
                      --publish 127.0.0.1:5011:5000 \
                      --env GROQ_API_KEY=smoke-test-placeholder \
                      --env PINECONE_API_KEY=smoke-test-placeholder \
                      "$IMAGE"
                    for attempt in $(seq 1 60); do
                      if curl --fail --silent http://127.0.0.1:5011/healthz >/dev/null; then
                        exit 0
                      fi
                      sleep 2
                    done
                    docker logs "$NAME"
                    exit 1
                '''
            }
        }

        stage('Push image') {
            steps {
                sh '''
                    set -eu
                    REGISTRY="$AWS_ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
                    # Avoid Docker Desktop's Windows credential helper on the WSL agent.
                    # This temporary config is removed after login and push complete.
                    DOCKER_CONFIG=$(mktemp -d)
                    export DOCKER_CONFIG
                    cleanup() { rm -rf "$DOCKER_CONFIG"; }
                    trap cleanup EXIT
                    aws ecr get-login-password --region "$AWS_REGION" \
                      | docker login --username AWS --password-stdin "$REGISTRY"
                    docker push "$REGISTRY/$ECR_REPOSITORY:$IMAGE_TAG"
                '''
            }
        }

        stage('Deploy to inactive environment') {
            steps {
                sh '''
                    set -eu
                    REGISTRY="$AWS_ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
                    ACTIVE_ENV=$(aws elasticbeanstalk describe-environments \
                      --application-name "$EB_APPLICATION" \
                      --query "Environments[?CNAME=='$EB_PRODUCTION_CNAME'].EnvironmentName | [0]" \
                      --output text)
                    test -n "$ACTIVE_ENV"
                    test "$ACTIVE_ENV" != "None"
                    if [ "$ACTIVE_ENV" = "$EB_ENV_BLUE" ]; then
                      TARGET_ENV="$EB_ENV_GREEN"
                    elif [ "$ACTIVE_ENV" = "$EB_ENV_GREEN" ]; then
                      TARGET_ENV="$EB_ENV_BLUE"
                    else
                      echo "Production CNAME belongs to unexpected environment: $ACTIVE_ENV" >&2
                      exit 1
                    fi
                    echo "$TARGET_ENV" > target-environment.txt

                    # Recreate the bundle so stale config from a previous workspace
                    # run cannot leak into a new application version.
                    rm -rf deploy-bundle
                    mkdir -p deploy-bundle/.ebextensions
                    python3 - "$REGISTRY/$ECR_REPOSITORY:$IMAGE_TAG" <<'PY'
import json, sys
with open('deploy-bundle/Dockerrun.aws.json', 'w', encoding='utf-8') as f:
    json.dump({
        'AWSEBDockerrunVersion': '1',
        'Image': {'Name': sys.argv[1], 'Update': 'true'},
        'Ports': [{'ContainerPort': '5000'}]
    }, f, indent=2)
PY
                    # This environment is single-instance with no load balancer, so
                    # do not add ELB process health-check options to the version bundle.
                    sed "s/ACCOUNT_ID/$AWS_ACCOUNT_ID/g" .ebextensions/secrets.config.example > deploy-bundle/.ebextensions/secrets.config
                    # Archive paths are explicit so Elastic Beanstalk receives
                    # Dockerrun.aws.json and .ebextensions directly at bundle root.
                    (cd deploy-bundle && zip -qr "../deploy-${BUILD_NUMBER}.zip" Dockerrun.aws.json .ebextensions)

                    BUCKET=$(aws elasticbeanstalk create-storage-location --query S3Bucket --output text)
                    GIT_SHORT=$(printf '%s' "$GIT_COMMIT" | cut -c1-8)
                    VERSION="docsensei-${BUILD_NUMBER}-${GIT_SHORT}"
                    KEY="application-versions/$VERSION.zip"
                    aws s3 cp "deploy-${BUILD_NUMBER}.zip" "s3://$BUCKET/$KEY"
                    aws elasticbeanstalk create-application-version \
                      --application-name "$EB_APPLICATION" \
                      --version-label "$VERSION" \
                      --source-bundle S3Bucket="$BUCKET",S3Key="$KEY" \
                      --process
                    # Version processing is asynchronous. Do not ask an environment
                    # to deploy the version until Beanstalk has validated it.
                    APP_VERSION_STATUS='PROCESSING'
                    for attempt in $(seq 1 60); do
                      APP_VERSION_STATUS=$(aws elasticbeanstalk describe-application-versions \
                        --region "$AWS_REGION" \
                        --application-name "$EB_APPLICATION" \
                        --version-labels "$VERSION" \
                        --query 'ApplicationVersions[0].Status' --output text)
                      if [ "$APP_VERSION_STATUS" = "PROCESSED" ]; then break; fi
                      if [ "$APP_VERSION_STATUS" = "FAILED" ]; then
                        echo "Elastic Beanstalk rejected application version $VERSION. Version-specific error events:" >&2
                        aws elasticbeanstalk describe-events \
                          --region "$AWS_REGION" \
                          --application-name "$EB_APPLICATION" \
                          --version-label "$VERSION" \
                          --severity ERROR \
                          --query 'Events[].[EventDate,Severity,Message]' \
                          --output table >&2 || true
                        exit 1
                      fi
                      sleep 5
                    done
                    if [ "$APP_VERSION_STATUS" != "PROCESSED" ]; then
                      echo "Could not confirm application version $VERSION; status=$APP_VERSION_STATUS." >&2
                      echo "If status is None, grant elasticbeanstalk:DescribeApplicationVersions on the DocSensei application-version ARN, then retry." >&2
                      exit 1
                    fi
                    # A paused environment reports Grey/No Data. Resume the single-instance
                    # environment before deploying; running environments keep their capacity.
                    for attempt in $(seq 1 90); do
                      TARGET_STATUS=$(aws elasticbeanstalk describe-environments \
                        --environment-names "$TARGET_ENV" \
                        --query 'Environments[0].Status' --output text)
                      if [ "$TARGET_STATUS" = "Ready" ]; then break; fi
                      if [ "$TARGET_STATUS" = "Terminated" ]; then
                        echo "Target environment is terminated: $TARGET_ENV" >&2
                        exit 1
                      fi
                      sleep 20
                    done
                    test "$TARGET_STATUS" = "Ready"
                    TARGET_HEALTH=$(aws elasticbeanstalk describe-environments \
                      --environment-names "$TARGET_ENV" \
                      --query 'Environments[0].Health' --output text)
                    if [ "$TARGET_HEALTH" = "Grey" ]; then
                      echo "Resuming paused single-instance environment $TARGET_ENV"
                      aws elasticbeanstalk update-environment \
                        --environment-name "$TARGET_ENV" \
                        --option-settings \
                          Namespace=aws:autoscaling:asg,OptionName=MinSize,Value=1 \
                          Namespace=aws:autoscaling:asg,OptionName=MaxSize,Value=1
                    fi

                    aws elasticbeanstalk update-environment \
                      --environment-name "$TARGET_ENV" \
                      --version-label "$VERSION"

                    # A new single-instance deployment can briefly report Red while the
                    # app starts and enhanced health catches up. Allow a 10-minute grace
                    # period before declaring the target unhealthy.
                    for attempt in $(seq 1 30); do
                      STATUS=$(aws elasticbeanstalk describe-environments \
                        --environment-names "$TARGET_ENV" \
                        --query 'Environments[0].Status' --output text)
                      HEALTH=$(aws elasticbeanstalk describe-environments \
                        --environment-names "$TARGET_ENV" \
                        --query 'Environments[0].Health' --output text)
                      if [ "$STATUS" = "Ready" ] && [ "$HEALTH" = "Green" ]; then break; fi
                      if [ "$STATUS" = "Terminated" ]; then
                        echo "Deployment failed: target environment is terminated" >&2
                        exit 1
                      fi
                      sleep 20
                    done
                    if [ "$STATUS" != "Ready" ] || [ "$HEALTH" != "Green" ]; then
                      echo "Deployment failed: status=$STATUS health=$HEALTH" >&2
                      echo "Recent Elastic Beanstalk events for $TARGET_ENV:" >&2
                      aws elasticbeanstalk describe-events \
                        --environment-name "$TARGET_ENV" \
                        --start-time "$(date -u -d '15 minutes ago' +%Y-%m-%dT%H:%M:%SZ)" \
                        --max-records 20 \
                        --query 'Events[].[EventDate,Severity,Message]' \
                        --output table >&2 || true
                      exit 1
                    fi
                    CNAME=$(aws elasticbeanstalk describe-environments \
                      --environment-names "$TARGET_ENV" \
                      --query 'Environments[0].CNAME' --output text)
                    curl --fail --silent --show-error "http://$CNAME/healthz"
                    echo "Deployed healthy version to inactive environment $TARGET_ENV"
                '''
            }
        }

        stage('Promote to production') {
            when {
                expression { return params.PROMOTE_AFTER_HEALTH_CHECK }
            }
            steps {
                script {
                    input message: 'The inactive environment passed its health check. Swap it into production?', ok: 'Swap production traffic'
                }
                sh '''
                    set -eu
                    ACTIVE_ENV=$(aws elasticbeanstalk describe-environments \
                      --application-name "$EB_APPLICATION" \
                      --query "Environments[?CNAME=='$EB_PRODUCTION_CNAME'].EnvironmentName | [0]" \
                      --output text)
                    TARGET_ENV=$(cat target-environment.txt)
                    aws elasticbeanstalk swap-environment-cnames \
                      --source-environment-name "$TARGET_ENV" \
                      --destination-environment-name "$ACTIVE_ENV"
                    printf '%s\n' "$ACTIVE_ENV" > former-production-environment.txt
                    for attempt in $(seq 1 60); do
                      if curl --fail --silent "http://$EB_PRODUCTION_CNAME/healthz" >/dev/null; then
                        echo "Production endpoint is healthy after promotion."
                        break
                      fi
                      sleep 5
                    done
                    curl --fail --silent --show-error "http://$EB_PRODUCTION_CNAME/healthz"
                    echo "Promoted $TARGET_ENV; former production is $ACTIVE_ENV."
                '''
                script {
                    input message: 'Check the production URL and application now. Continue to pause the former production environment to reduce instance charges?', ok: 'Pause former environment'
                }
                sh '''
                    set -eu
                    FORMER_ENV=$(cat former-production-environment.txt)
                    aws elasticbeanstalk update-environment \
                      --environment-name "$FORMER_ENV" \
                      --option-settings \
                        Namespace=aws:autoscaling:asg,OptionName=MinSize,Value=0 \
                        Namespace=aws:autoscaling:asg,OptionName=MaxSize,Value=0
                    echo "Requested pause of former production environment $FORMER_ENV."
                '''
            }
        }
    }
}
