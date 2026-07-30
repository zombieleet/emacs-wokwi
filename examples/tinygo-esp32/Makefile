TARGET    := esp32-coreboard-v2
BUILD_DIR := build
FIRMWARE  := $(BUILD_DIR)/firmware.elf

.PHONY: build simulate lint clean

build:
	mkdir -p $(BUILD_DIR)
	tinygo build -target=$(TARGET) -o $(FIRMWARE) .

simulate: build
	wokwi-cli . --interactive --timeout 300000

lint:
	wokwi-cli lint .

clean:
	rm -rf $(BUILD_DIR)
