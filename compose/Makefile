.PHONY: secrets render up aws local-aws down clean logs ps smoke

secrets:  ## generate compose/.env (random passwords + JWT key pair) if it does not exist yet
	@[ -f .env ] || ../scripts/gen-secrets.sh --compose

render:   ## regenerate compose/generated/ from the Helm templates
	./render.sh

up: secrets render  ## start the whole system (http://localhost)
	docker compose up -d --wait --wait-timeout 240

aws: secrets render ## same, plus serverless notifications (needs AWS values in .env)
	docker compose --profile aws up -d

# Serverless notifications without an AWS account: local SQS (ElasticMQ), DynamoDB Local and the function's runner.
# The values are exported only for this command, so they win over compose/.env.
local-aws: secrets render ## same, plus serverless notifications on a local SQS / Lambda / DynamoDB
	NOTIFICATIONS_PROCESSOR=$${NOTIFICATIONS_PROCESSOR:-lambda} \
	SQS_SERVICE_URL=http://elasticmq:9324 \
	SQS_QUEUE_URL=http://elasticmq:9324/000000000000/fiap-notifications \
	DYNAMO_LOCAL_URL=http://dynamodb-local:8000 \
	DYNAMO_LOCAL_TABLE=fiap-notifications \
	NOTIFICATIONS_LAMBDA_TARGET=local \
	AWS_REGION=us-east-2 \
	docker compose --profile local-aws up -d

down:     ## stop everything, keep the data
	docker compose --profile aws --profile local-aws down

clean:    ## stop everything and delete all data volumes
	docker compose --profile aws --profile local-aws down -v

logs:
	docker compose logs -f --tail=100

ps:
	docker compose ps

smoke:    ## end-to-end checks against the running gateway
	CREDENTIALS_FROM=compose ../scripts/smoke.sh http://localhost:$${GATEWAY_PORT:-80}
