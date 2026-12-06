# One repository per environment: <env>/file-converter.
#   dev : images built by the CI pipeline
#   uat, prod : images copied by scripts/60-promote.sh (the same bytes, already tested)
resource "aws_ecr_repository" "app" {
  name                 = "${var.environment}/${var.app_name}"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = var.environment != "prod"

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = {
    Name = "${local.name_prefix}-${var.app_name}"
  }
}

resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name
  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged images after 7 days"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 7
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep the most recent images"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = var.ecr_keep_images
        }
        action = { type = "expire" }
      }
    ]
  })
}

# The kubelet pulls with the worker node role (ECR credential provider).
resource "aws_iam_role_policy_attachment" "worker_ecr_pull" {
  count      = var.attach_ecr_pull_to_worker_role ? 1 : 0
  role       = element(split("/", var.worker_role_arn), length(split("/", var.worker_role_arn)) - 1)
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}
