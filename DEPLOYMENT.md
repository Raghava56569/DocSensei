# DocSensei deployment preparation

## Deployment target

- Elastic Beanstalk Standard Docker on Amazon Linux 2023
- Amazon ECR image tagged per Jenkins build
- Jenkins pipeline on a Linux agent with Docker, AWS CLI v2, `curl`, `zip`, and Python 3
- Two Beanstalk environments (`DocSensei-blue` and `DocSensei-green`), each with its own Application Load Balancer
- HTTP listener only, per the current constraint
- GoDaddy `www` CNAME points to the stable production Elastic Beanstalk CNAME; configure root-domain forwarding to `www`

## Before connecting AWS or creating resources

1. Rotate the Pinecone and Groq credentials that were included in the original ZIP. Do not copy `.env` into this directory or the image.
2. Put the replacement credentials in Systems Manager Parameter Store or Secrets Manager, then configure the Beanstalk environments to reference those ARNs.
3. Confirm the AWS account and `ap-south-2` region in the AWS console. The local AWS CLI is not currently authenticated.
4. Start Docker Desktop and verify the engine is reachable. It is currently not reachable from the CLI.
5. Provide Jenkins with a Linux build agent that has Docker and AWS CLI v2. Give it a restricted IAM role or Jenkins-managed AWS credential integration. Do not add AWS access keys to source files.
6. Create or identify a Git remote that Jenkins can check out. The Jenkins installation/runtime location has not been provided, and the current shell could not inspect Windows services.
7. Create the ECR repository, Beanstalk application, blue/green environments, ECR-pull instance profile, and SSM secret references. These create AWS resources and may incur charges.
8. Configure Jenkins job parameters from the Jenkinsfile. `EB_PRODUCTION_CNAME` must be the stable Beanstalk CNAME that the GoDaddy `www` record will point to.

## Release flow

Jenkins builds an AMD64 CPU-only image, runs a `/healthz` container smoke check, pushes the image to ECR, packages a Beanstalk Docker source bundle, and deploys it to whichever environment does not own the configured production CNAME. It tests that environment's `/healthz` endpoint. Production promotion is a separate opt-in parameter and requires a Jenkins manual approval. The former production environment remains available for rollback.

The application currently keeps retrieval and chat state in process memory. This first pipeline can validate a single-tenant deployment, but reliable user sessions across instance replacement and blue/green swaps require moving that state to shared durable storage before production use.

## Local checks

The Dockerfile uses Python 3.11, CPU-only PyTorch, and includes Tesseract/Poppler for OCR. Dependencies in `requirements.txt` are not pinned yet, so builds are not fully reproducible; lock compatible versions after the first successful build and dependency review.
