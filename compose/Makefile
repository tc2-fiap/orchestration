.PHONY: secrets render up aws down clean logs ps smoke

secrets:  ## generate compose/.env (random passwords + JWT key pair) if it does not exist yet
	@[ -f .env ] || ../scripts/gen-secrets.sh --compose

render:   ## regenerate compose/generated/ from the Helm templates
	./render.sh

up: secrets render  ## start the whole system (http://localhost)
	docker compose up -d --wait --wait-timeout 240

aws: secrets render ## same, plus serverless notifications (needs AWS values in .env)
	docker compose --profile aws up -d

down:     ## stop everything, keep the data
	docker compose --profile aws down

clean:    ## stop everything and delete all data volumes
	docker compose --profile aws down -v

logs:
	docker compose logs -f --tail=100

ps:
	docker compose ps

smoke:    ## end-to-end checks against the running gateway
	../scripts/smoke.sh http://localhost:$${GATEWAY_PORT:-80}
