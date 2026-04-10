.PHONY: help deploy-primary deploy-dr validate failover failback sync-eks

help:
	@echo "Targets:"
	@echo "  deploy-primary   Deploy primary region infrastructure (us-east-1)"
	@echo "  deploy-dr        Deploy DR region infrastructure (us-west-2)"
	@echo "  validate         Run DR readiness check"
	@echo "  failover         Execute failover to DR region"
	@echo "  failback         Execute failback to primary region"
	@echo "  sync-eks         Sync EKS manifests from primary to DR"
	@echo "  test-dry-run     Run failover in dry-run mode"

deploy-primary:
	cd terraform/environments/primary && terraform init -backend-config=backend.hcl && terraform apply

deploy-dr:
	cd terraform/environments/dr && terraform init -backend-config=backend.hcl && terraform apply

validate:
	./scripts/validation/dr-readiness-check.sh

failover:
	./scripts/failover/failover.sh --target-region us-west-2 --reason "$(REASON)"

failback:
	./scripts/failback/failback.sh

sync-eks:
	./eks/sync/sync-manifests.sh

test-dry-run:
	./scripts/failover/failover.sh --target-region us-west-2 --reason "DR test" --dry-run
