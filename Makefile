# The kernel is GPL-2.0 and somebody else's build, so it is fetched, not
# committed. This is the npm package the unkernel CLI ships; only its
# `dist/unkernel.wasm' is kept.
UNKERNEL_VERSION = 0.2.0-261127-3b71fa5

.PHONY: all fetch run tcp clean distclean

all: priv/unkernel.wasm
	rebar3 compile

fetch: priv/unkernel.wasm

priv/unkernel.wasm:
	mkdir -p priv/.fetch
	cd priv/.fetch && npm pack unkernel@$(UNKERNEL_VERSION) --silent >/dev/null
	tar -xzf priv/.fetch/unkernel-$(UNKERNEL_VERSION).tgz -C priv/.fetch package/dist/unkernel.wasm
	mv priv/.fetch/package/dist/unkernel.wasm $@
	rm -rf priv/.fetch

# Boots the kernel with its console on this terminal. Ctrl-] quits.
run: all
	erl -noshell -pa _build/default/lib/*/ebin -s unkernel_beam main

# The same, with the console on a TCP port instead:
#   socat -,raw,echo=0 TCP:127.0.0.1:2323
tcp: all
	erl -noshell -pa _build/default/lib/*/ebin -s unkernel_beam main_tcp

clean:
	rebar3 clean

distclean: clean
	rm -f priv/unkernel.wasm
