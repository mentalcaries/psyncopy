BLOOD ?= $(HOME)/.blood/bin/blood
APP = dist/PSync.app

.PHONY: app verify
app:
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp design/PSync.icns $(APP)/Contents/Resources/Fold.icns
	cp Info.plist $(APP)/Contents/
	$(BLOOD) build -o $(APP)/Contents/MacOS/PSync
	codesign --force -s - $(APP)
	codesign --verify --strict $(APP)
	touch $(APP)

verify:
	$(BLOOD) check
	$(BLOOD) test
	$(BLOOD) lint
