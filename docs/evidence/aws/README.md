# AWS evidence

Collected from a real run of Step 3 and the deploy stage of Step 2, after which
every resource was destroyed:

| File | What it shows |
|---|---|
| `terraform-plan.txt` | `terraform plan -var-file=environments/staging.tfvars` |
| `terraform-apply.txt` | the apply and its outputs |
| `deploy-run.md` | the GitHub Actions deploy run: SSM output, smoke test, rollback test |
| `cloudwatch-logs.txt` | the container's JSON logs in CloudWatch Logs |
| `terraform-destroy.txt` | the clean-up |

Status: **pending**. This folder is filled in once the AWS account is connected.
