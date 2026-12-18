.PHONY: build test test-macos clean chrome-package

chrome-package:
	python3 tools/package-chrome-installer.py . install_chrome

build:
	./build.sh

test: build
ifeq ($(shell uname -s),Linux)
	./tests/test-static.sh
	./tests/test-installer-entrypoint.sh
	./macos/tests/test-static.sh
	./tests/test-install-amnezia.sh
	./tests/test-auto-mtu.sh
	./tests/test-mtu-hook.sh
	./tests/test-myloc.sh
	./tests/test-git-via.sh
	./tests/test-functions.sh
	./tests/test-list.sh
	./tests/test-unified-commands.sh
	./tests/test-managed-clients.sh
	./tests/test-web-client.sh
	./tests/test-chrome-extension.sh
	./tests/test-set-via.sh
	./tests/test-server-reinstall.sh
	./tests/test-gateway-autoconfig.sh
	./tests/test-remote-downgrade.sh
	./tests/test-cloak-server.sh
	./tests/test-fixed-ip.sh
	./tests/test-client-routing.sh
	./tests/test-backup.sh
	./tests/test-amneziawg.sh
	./tests/test-anyconnect.sh
	./tests/test-endpoint-rotation.sh
	./tests/test-boot-readiness.sh
	./tests/test-awg-server.sh
	./tests/test-split-tunnel.sh
	./tests/test-split-dns.sh
	./tests/test-nsswitch.sh
	./tests/test-wg-apparmor.sh
else
	./macos/tests/test-static.sh
	./tests/test-anyconnect.sh
	./tests/test-endpoint-rotation.sh
	./tests/test-boot-readiness.sh
endif

test-macos:
	./macos/tests/test-static.sh

clean:
	rm -f install_linux install_macos install_chrome
