.PHONY: app universal run dev test demo clean

app:        ## Build build/TrueLine.app for this Mac (Apple Development signed if available)
	scripts/build-app.sh

universal:  ## Build a universal (Apple silicon + Intel) app
	scripts/build-app.sh universal

run: app    ## Build and launch
	open build/TrueLine.app

dev:        ## Build and launch "TrueLine Dev" (own icon, settings and data)
	scripts/build-app.sh dev
	open "build/TrueLine Dev.app"

test:       ## Run engine unit + call-flow tests
	swift test

demo:       ## Local SIP server with an echo test (600) and a bot (bob)
	swift run trueline-demo

clean:
	rm -rf .build build
