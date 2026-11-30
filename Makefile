# The kernel is GPL-2.0 and somebody else's build, so it is fetched, not
# committed. This is the npm package the unkernel CLI ships; only its
# `dist/unkernel.wasm' is kept.
UNKERNEL_VERSION = 0.3.0-261130-3ef745b

.PHONY: all fetch unit hot alpine debian run tcp shell test boot-test docs clean distclean FORCE

all: priv/unkernel.wasm
	rebar3 compile

fetch: priv/unkernel.wasm

# Fetched again when UNKERNEL_VERSION changes: the stamp is rewritten only
# then, and a kernel older than its stamp is replaced.
priv/unkernel.wasm: priv/unkernel.version
	mkdir -p priv/.fetch
	cd priv/.fetch && npm pack unkernel@$(UNKERNEL_VERSION) --silent >/dev/null
	tar -xzf priv/.fetch/unkernel-$(UNKERNEL_VERSION).tgz -C priv/.fetch package/dist/unkernel.wasm
	mv priv/.fetch/package/dist/unkernel.wasm $@
	rm -rf priv/.fetch

priv/unkernel.version: FORCE
	@echo '$(UNKERNEL_VERSION)' | cmp -s - $@ || echo '$(UNKERNEL_VERSION)' > $@

# The kernel's compiled code, built ahead of time from the functions a boot to
# the prompt spends its time in (`priv/unkernel.hot'), which `uk_vm' loads
# while it starts the kernel. A few minutes and 6 GB of memory; without it
# the kernel boots interpreted. A unit fits one erlang_wasm
# release, so the script runs again when `rebar.lock' changes and builds the
# unit again if it was made for another release: the new release would refuse
# the old one at boot and the kernel would boot interpreted, without an error.
unit: all priv/unkernel.wasm.unit

priv/unkernel.wasm.unit: priv/unkernel.wasm priv/unkernel.hot rebar.lock
	escript _build/default/lib/wasm/scripts/wasm-units.escript _build/default/lib/unkernel_beam

# Writes `priv/unkernel.hot' again from boots of this kernel, about seven
# minutes. A function index belongs to one kernel build, so run it when
# UNKERNEL_VERSION changes and commit the list with the new version.
hot: all
	escript scripts/hot-functions.escript

# The distro images of the unkernel release that goes with the kernel,
# checked against the release's index: Alpine (4 MB) and Debian (78 MB).
alpine debian: %: priv/%.erofs

priv/%.erofs: priv/unkernel.version
	escript scripts/fetch-distro.escript $(UNKERNEL_VERSION) $*

# Boots the kernel with its console on this terminal. Ctrl-] quits.
# DISTRO=alpine or debian boots that distro instead of the base shell,
# DATA=PATH keeps its changes on a data disk there, NET=1 gives the
# guest a network, and RESTORE=FILE starts from a snapshot instead.
run: all $(if $(DISTRO),priv/$(DISTRO).erofs)
	erl -noshell -pa _build/default/lib/*/ebin -s unkernel_beam main \
	    $(if $(DISTRO),distro=$(DISTRO)) $(if $(DATA),data=$(DATA)) $(if $(NET),net) \
	    $(if $(RESTORE),restore=$(RESTORE))

# The same, with the console on a TCP port instead:
#   socat -,raw,echo=0 TCP:127.0.0.1:2323
tcp: all
	erl -noshell -pa _build/default/lib/*/ebin -s unkernel_beam main_tcp

# An Erlang shell with everything loaded, to drive a machine by hand:
#   {ok, Vm} = unkernel_beam:boot(#{}).
shell: all
	erl -pa _build/default/lib/*/ebin

test:
	rebar3 ct

# Boots the kernel: a few minutes.
boot-test: priv/unkernel.wasm
	UNKERNEL_BOOT=1 rebar3 ct --suite uk_boot_SUITE

docs:
	rebar3 ex_doc

clean:
	rebar3 clean

distclean: clean
	rm -f priv/unkernel.wasm priv/unkernel.version priv/*.erofs
