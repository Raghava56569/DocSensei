pipeline {
    // The Linux Jenkins agent needs Docker, AWS CLI v2, curl, zip, Python 3, and Git.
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
        string(name: 'EB_PRODUCTION_CNAME', defaultValue: '', description: 'Production Elastic Beanstalk CNAME')
        booleanParam(
            name: 'PROMOTE_AFTER_HEALTH_CHECK',
            defaultValue: false,
            description: 'Promote only after the inactive environment passes its health check'
        )
    }

    environment {
        ECR_REPOSITORY = 'docsensei'
        IMAGE_TAG = "build-${env.BUILD_NUMBER}"
        AWS_ACCESS_KEY_ID = credentials('docsensei-aws-access-key-id')
        AWS_SECRET_ACCESS_KEY = credentials('docsensei-aws-secret-access-key')
    }

    stages {
        stage('Preflight') {
            steps {
                sh '''
                    set -eu
                    test -n "$AWS_REGION"
                    test -n "$AWS_ACCOUNT_ID"
                    test -n "$EB_APPLICATION"
                    test -n "$EB_ENV_BLUE"
                    test -n "$EB_ENV_GREEN"
                    test -n "$EB_PRODUCTION_CNAME"

                    ACTUAL_ACCOUNT=$(aws sts get-caller-identity \
                      --region "$AWS_REGION" \
                      --query Account \
                      --output text)
                    test "$ACTUAL_ACCOUNT" = "$AWS_ACCOUNT_ID"

                    docker info >/dev/null
                    python3 --version
                    git --version
                '''
            }
        }

        stage('Build image') {
            steps {
                sh '''
                    set -eu
                    IMAGE="$AWS_ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com/$ECR_REPOSITORY:$IMAGE_TAG"

                    docker build --platform linux/amd64 \
                      --tag "$IMAGE" .
                '''
            }
        }

        stage('Container smoke check') {
            steps {
                sh '''
                    set -eu
                    IMAGE="$AWS_ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com/$ECR_REPOSITORY:$IMAGE_TAG"
                    NAME="docsensei-smoke-$BUILD_NUMBER"

                    cleanup() {
                      docker rm -f "$NAME" >/dev/null 2>&1 || true
                    }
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

                    # Use a temporary Docker config so the WSL agent does not use
                    # a Windows Docker credential helper.
                    DOCKER_CONFIG=$(mktemp -d)
                    export DOCKER_CONFIG

                    cleanup() {
                      rm -rf "$DOCKER_CONFIG"
                    }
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
                      --region "$AWS_REGION" \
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

                    # Rebuild the bundle on every run to avoid stale files.
                    rm -rf deploy-bundle
                    mkdir -p deploy-bundle/.ebextensions

                    python3 - "$REGISTRY/$ECR_REPOSITORY:$IMAGE_TAG" <<'PY'
import json
import sys

with open('deploy-bundle/Dockerrun.aws.json', 'w', encoding='utf-8') as f:
    json.dump({
        'AWSEBDockerrunVersion': '1',
        'Image': {
            'Name': sys.argv[1],
            'Update': 'true'
        },
        'Ports': [
            {'ContainerPort': '5000'}
        ]
    }, f, indent=2)
PY

                    test -f .ebextensions/secrets.config.example
                    sed "s/ACCOUNT_ID/$AWS_ACCOUNT_ID/g" \
                      .ebextensions/secrets.config.example \
                      > deploy-bundle/.ebextensions/secrets.config
                    test -s deploy-bundle/.ebextensions/secrets.config

                    # Put Dockerrun.aws.json and .ebextensions at the bundle root.
                    (cd deploy-bundle && zip -qr "../deploy-${BUILD_NUMBER}.zip" \
                      Dockerrun.aws.json .ebextensions)

                    BUCKET=$(aws elasticbeanstalk create-storage-location \
                      --region "$AWS_REGION" \
                      --query S3Bucket \
                      --output text)

                    GIT_SHORT=$(git rev-parse --short=8 HEAD)
                    VERSION="docsensei-${BUILD_NUMBER}-${GIT_SHORT}"
                    KEY="application-versions/$VERSION.zip"

                    aws s3 cp "deploy-${BUILD_NUMBER}.zip" "s3://$BUCKET/$KEY" \
                      --region "$AWS_REGION"

                    # Pre-process the S3 source bundle so Beanstalk validates
                    # Dockerrun.aws.json and .ebextensions before any environment update.
                    aws elasticbeanstalk create-application-version \
                      --region "$AWS_REGION" \
                      --application-name "$EB_APPLICATION" \
                      --version-label "$VERSION" \
                      --source-bundle "S3Bucket=$BUCKET,S3Key=$KEY" \
                      --process

                    APP_VERSION_STATUS='PROCESSING'
                    for attempt in $(seq 1 60); do
                      APP_VERSION_STATUS=$(aws elasticbeanstalk describe-application-versions \
                        --region "$AWS_REGION" \
                        --application-name "$EB_APPLICATION" \
                        --version-labels "$VERSION" \
                        --query 'ApplicationVersions[0].Status' \
                        --output text)

                      echo "Beanstalk version $VERSION validation status: $APP_VERSION_STATUS"

                      if [ "$APP_VERSION_STATUS" = "PROCESSED" ]; then
                        break
                      fi

                      if [ "$APP_VERSION_STATUS" = "FAILED" ]; then
                        echo "Elastic Beanstalk rejected application version $VERSION during source-bundle validation." >&2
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
                      echo "Timed out validating application version $VERSION; status=$APP_VERSION_STATUS." >&2
                      aws elasticbeanstalk describe-events \
                        --region "$AWS_REGION" \
                        --application-name "$EB_APPLICATION" \
                        --version-label "$VERSION" \
                        --query 'Events[].[EventDate,Severity,Message]' \
                        --output table >&2 || true
                      exit 1
                    fi
                    # Wait for the inactive environment to be ready.
                    for attempt in $(seq 1 90); do
                      TARGET_STATUS=$(aws elasticbeanstalk describe-environments \
                        --region "$AWS_REGION" \
                        --environment-names "$TARGET_ENV" \
                        --query 'Environments[0].Status' \
                        --output text)

                      if [ "$TARGET_STATUS" = "Ready" ]; then
                        break
                      fi

                      if [ "$TARGET_STATUS" = "Terminated" ] || \
                         [ "$TARGET_STATUS" = "None" ]; then
                        echo "Target environment is unavailable: $TARGET_ENV (status=$TARGET_STATUS)" >&2
                        exit 1
                      fi

                      sleep 20
                    done

                    if [ "$TARGET_STATUS" != "Ready" ]; then
                      echo "Timed out waiting for $TARGET_ENV to become Ready; status=$TARGET_STATUS." >&2
                      exit 1
                    fi

                    TARGET_HEALTH=$(aws elasticbeanstalk describe-environments \
                      --region "$AWS_REGION" \
                      --environment-names "$TARGET_ENV" \
                      --query 'Environments[0].Health' \
                      --output text)

                    # Resume a paused single-instance environment before deploying.
                    if [ "$TARGET_HEALTH" = "Grey" ]; then
                      echo "Resuming paused environment $TARGET_ENV."

                      aws elasticbeanstalk update-environment \
                        --region "$AWS_REGION" \
                        --environment-name "$TARGET_ENV" \
                        --option-settings \
                          Namespace=aws:autoscaling:asg,OptionName=MinSize,Value=1 \
                          Namespace=aws:autoscaling:asg,OptionName=MaxSize,Value=1

                      for attempt in $(seq 1 90); do
                        TARGET_STATUS=$(aws elasticbeanstalk describe-environments \
                          --region "$AWS_REGION" \
                          --environment-names "$TARGET_ENV" \
                          --query 'Environments[0].Status' \
                          --output text)

                        if [ "$TARGET_STATUS" = "Ready" ]; then
                          break
                        fi

                        sleep 20
                      done

                      if [ "$TARGET_STATUS" != "Ready" ]; then
                        echo "Environment did not become Ready after resuming: $TARGET_ENV (status=$TARGET_STATUS)." >&2
                        exit 1
                      fi
                    fi

                    aws elasticbeanstalk update-environment \
                      --region "$AWS_REGION" \
                      --environment-name "$TARGET_ENV" \
                      --version-label "$VERSION"

                    # Require Beanstalk to report this exact version as running.
                    STATUS='Unknown'
                    HEALTH='Unknown'
                    RUNNING_VERSION='Unknown'

                    for attempt in $(seq 1 30); do
                      ENV_STATE=$(aws elasticbeanstalk describe-environments \
                        --region "$AWS_REGION" \
                        --environment-names "$TARGET_ENV" \
                        --query 'Environments[0].[Status,Health,VersionLabel]' \
                        --output text)

                      STATUS=$(printf '%s\\n' "$ENV_STATE" | awk '{print $1}')
                      HEALTH=$(printf '%s\\n' "$ENV_STATE" | awk '{print $2}')
                      RUNNING_VERSION=$(printf '%s\\n' "$ENV_STATE" | awk '{print $3}')

                      if [ "$STATUS" = "Ready" ] && \
                         [ "$HEALTH" = "Green" ] && \
                         [ "$RUNNING_VERSION" = "$VERSION" ]; then
                        break
                      fi

                      if [ "$STATUS" = "Terminated" ] || [ "$STATUS" = "None" ]; then
                        echo "Target environment is unavailable: $TARGET_ENV (status=$STATUS)." >&2
                        exit 1
                      fi

                      sleep 20
                    done

                    if [ "$STATUS" != "Ready" ] || \
                       [ "$HEALTH" != "Green" ] || \
                       [ "$RUNNING_VERSION" != "$VERSION" ]; then
                      echo "Deployment not confirmed: status=$STATUS health=$HEALTH running_version=$RUNNING_VERSION expected_version=$VERSION" >&2

                      aws elasticbeanstalk describe-events \
                        --region "$AWS_REGION" \
                        --environment-name "$TARGET_ENV" \
                        --max-records 30 \
                        --query 'Events[].[EventDate,Severity,Message]' \
                        --output table >&2 || true

                      exit 1
                    fi

                    CNAME=$(aws elasticbeanstalk describe-environments \
                      --region "$AWS_REGION" \
                      --environment-names "$TARGET_ENV" \
                      --query 'Environments[0].CNAME' \
                      --output text)

                    HEALTH_BODY=$(curl --fail --silent --show-error "http://$CNAME/healthz")

                    printf '%s' "$HEALTH_BODY" | python3 -c '
import json
import sys

response = json.load(sys.stdin)
sys.exit(0 if response.get("status") == "ok" else 1)
'

                    echo "DocSensei version $VERSION is running and its health endpoint passed."
                '''
            }
        }

        stage('Promote to production') {
            when {
                expression { return params.PROMOTE_AFTER_HEALTH_CHECK }
            }
            steps {
                script {
                    input(
                        message: 'The inactive environment passed its health check. Swap it into production?',
                        ok: 'Swap production traffic'
                    )
                }

                sh '''
                    set -eu

                    ACTIVE_ENV=$(aws elasticbeanstalk describe-environments \
                      --region "$AWS_REGION" \
                      --application-name "$EB_APPLICATION" \
                      --query "Environments[?CNAME=='$EB_PRODUCTION_CNAME'].EnvironmentName | [0]" \
                      --output text)

                    TARGET_ENV=$(cat target-environment.txt)

                    test -n "$ACTIVE_ENV"
                    test "$ACTIVE_ENV" != "None"
                    test -n "$TARGET_ENV"

                    aws elasticbeanstalk swap-environment-cnames \
                      --region "$AWS_REGION" \
                      --source-environment-name "$TARGET_ENV" \
                      --destination-environment-name "$ACTIVE_ENV"

                    printf '%s\\n' "$ACTIVE_ENV" > former-production-environment.txt

                    # Confirm the production CNAME resolves to the new version.
                    PRODUCTION_ENV='None'
                    PRODUCTION_VERSION='None'

                    for attempt in $(seq 1 60); do
                      PRODUCTION_ENV=$(aws elasticbeanstalk describe-environments \
                        --region "$AWS_REGION" \
                        --application-name "$EB_APPLICATION" \
                        --query "Environments[?CNAME=='$EB_PRODUCTION_CNAME'].EnvironmentName | [0]" \
                        --output text)

                      if [ -n "$PRODUCTION_ENV" ] && [ "$PRODUCTION_ENV" != "None" ]; then
                        PRODUCTION_VERSION=$(aws elasticbeanstalk describe-environments \
                          --region "$AWS_REGION" \
                          --environment-names "$PRODUCTION_ENV" \
                          --query 'Environments[0].VersionLabel' \
                          --output text)
                      fi

                      if [ "$PRODUCTION_VERSION" = "$VERSION" ]; then
                        break
                      fi

                      sleep 5
                    done

                    if [ "$PRODUCTION_VERSION" != "$VERSION" ]; then
                      echo "Production CNAME is not serving expected version $VERSION; current version=$PRODUCTION_VERSION." >&2
                      exit 1
                    fi

                    PRODUCTION_HEALTH=$(curl --fail --silent --show-error \
                      "http://$EB_PRODUCTION_CNAME/healthz")

                    printf '%s' "$PRODUCTION_HEALTH" | python3 -c '
import json
import sys

response = json.load(sys.stdin)
sys.exit(0 if response.get("status") == "ok" else 1)
'

                    echo "Promoted $TARGET_ENV. Former production environment: $ACTIVE_ENV."
                '''

                script {
                    input(
                        message: 'Check the production URL and application. Pause the former environment to reduce instance charges?',
                        ok: 'Pause former environment'
                    )
                }

                sh '''
                    set -eu
                    FORMER_ENV=$(cat former-production-environment.txt)

                    aws elasticbeanstalk update-environment \
                      --region "$AWS_REGION" \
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