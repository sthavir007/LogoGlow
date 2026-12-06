PREFIX ?= /usr/local

logoglow: main.m
	clang -O2 -fobjc-arc -framework Foundation main.m -o logoglow

install: logoglow
	install -d $(PREFIX)/bin
	install -m 755 logoglow $(PREFIX)/bin/logoglow

uninstall:
	rm -f $(PREFIX)/bin/logoglow

clean:
	rm -f logoglow
