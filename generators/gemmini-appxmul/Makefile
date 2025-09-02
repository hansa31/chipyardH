MUL ?= DefaultExact
CONFIG ?= GemminiRocketConfig

.PHONY: all build generate-custom-mul

all: build

generate-custom-mul:
	@echo "[AppxMul] Using $(MUL)"
	cp muls/$(MUL).scala ../gemmini/src/main/scala/gemmini/CustomINT8MUL.scala
	# Replace the class name with CustomINT8MUL inside the copied file
	sed -i 's/class $(MUL)/class CustomINT8MUL/' ../gemmini/src/main/scala/gemmini/CustomINT8MUL.scala

build: generate-custom-mul
	$(MAKE) -C ../../sims/verilator CONFIG=$(CONFIG)