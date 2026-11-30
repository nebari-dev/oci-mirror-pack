# Local e2e loop. Requires docker, kind, helm and kubectl.
#   make kind-up     create (or reuse) the kind cluster and install the chart
#   make e2e         run the journeys against it (CASES="cold push-refused" to pick)
# Run from dev/ (make -C dev ...).
#   make down        delete the cluster
STORAGE ?= filesystem
CASES ?=

.PHONY: kind-up e2e down
kind-up:
	STORAGE=$(STORAGE) bash ../tests/e2e/kind-e2e.sh up
e2e:
	STORAGE=$(STORAGE) bash ../tests/e2e/kind-e2e.sh test $(CASES)
down:
	bash ../tests/e2e/kind-e2e.sh down
