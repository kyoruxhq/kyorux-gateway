# Kyorux-specific Make targets (included from the top-level Makefile).

.PHONY: brand kyorux-smoke

brand: ## regenerate logos (SVG + PNG) in docs/brand
	cd tools/brand && python3 build.py && ./export.sh

kyorux-smoke: ## smoke test a Kyorux image: make kyorux-smoke IMAGE=<image>
	kyorux/test/smoke.sh $(IMAGE)
