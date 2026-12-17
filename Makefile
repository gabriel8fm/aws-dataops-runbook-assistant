# Offline checks need no AWS account. `make aws-smoke` creates billable resources.
PYTHON ?= python3
VENV   ?= .venv
DBT_ENV = RUNBOOK_DATA_BUCKET=ci-data ATHENA_RESULTS_BUCKET=ci-results AWS_REGION=us-east-1

.PHONY: test test-python demo evaluate venv contract dbt-parse tf-test emulator-test check aws-smoke

test: test-python demo evaluate        ## Standard library only (Python 3.11+)

test-python:
	$(PYTHON) -m unittest discover -s tests -v

demo:
	$(PYTHON) pipeline.py demo

evaluate:
	$(PYTHON) runbook.py evaluate

venv:                                  ## boto3, dbt-core and dbt-athena (Python 3.11 to 3.13)
	$(PYTHON) -m venv $(VENV)
	$(VENV)/bin/pip install -q -r requirements-aws.txt

dbt-parse:                             ## Parse dbt without an AWS connection
	$(DBT_ENV) $(VENV)/bin/dbt parse --project-dir dbt --profiles-dir dbt

contract: dbt-parse                    ## botocore-stubbed AWS tests and dbt graph tests
	$(VENV)/bin/python -m unittest tests.test_aws_contract tests.test_dbt_graph -v

tf-test:                               ## fmt, validate, tflint and mocked-provider plan tests
	cd infra && terraform fmt -check -recursive && terraform init -backend=false -input=false \
	  && terraform validate && terraform test
	cd infra && tflint --init && tflint --recursive --config "$$PWD/.tflint.hcl"

emulator-test:                         ## Docker: apply, verify and destroy against moto (no AWS account)
	PYTHON="$(abspath $(VENV))/bin/python" ./scripts/emulator_test.sh

check: test contract tf-test emulator-test  ## Everything CI runs

aws-smoke:                             ## Real AWS run; read README "AWS mode" first
	./scripts/aws_smoke_test.sh
