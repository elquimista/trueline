.PHONY: app universal run test demo clean

app:        ## Build build/TrueLine.app for this Mac (Apple Development signed if available)
	scripts/build-app.sh

universal:  ## Build a universal (Apple silicon + Intel) app
	scripts/build-app.sh universal

run: app    ## Build and launch
	open build/TrueLine.app

test:       ## Run engine unit + call-flow tests
	swift test

demo:       ## Local SIP server with an echo test (600) and a bot (bob)
	swift run trueline-demo

clean:
	rm -rf .build build
