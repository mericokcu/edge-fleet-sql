DC   := docker compose
PSQL := $(DC) exec -T db psql -U fleet -d fleet -v ON_ERROR_STOP=1

EVENTS  ?= 5000000
DEVICES ?= 600

.PHONY: up down psql schema seed load indexes reset plan-before plan-after

# On a fresh volume the image runs initdb and then restarts the server. A single
# pg_isready can catch that temporary instance and report ready a moment before the
# socket disappears, so wait for the compose healthcheck and then require three
# consecutive successes before handing back.
up:
	$(DC) up -d --wait
	@printf 'waiting for postgres'
	@ok=0; until [ $$ok -ge 3 ]; do \
		if $(DC) exec -T db pg_isready -U fleet -d fleet >/dev/null 2>&1; \
		then ok=$$((ok+1)); else ok=0; fi; \
		printf '.'; sleep 1; \
	done; echo ' ready'

down:
	$(DC) down -v

psql:
	$(DC) exec db psql -U fleet -d fleet

schema:
	$(PSQL) -f /work/schema/001_core.sql

seed:
	$(PSQL) -v events=$(EVENTS) -v devices=$(DEVICES) -f /work/seed/generate.sql

# Deliberately does NOT create indexes: that is what `make indexes` is for, so
# every query can be measured on both sides of the line.
load: schema seed

indexes:
	$(PSQL) -f /work/schema/002_indexes.sql

reset: down up load

# make plan-before Q=001-p95-latency-by-hardware
plan-before:
	@$(PSQL) -f /work/queries/$(Q).sql

plan-after: indexes
	@$(PSQL) -f /work/queries/$(Q).sql
