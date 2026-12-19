HARBOR_VERSION ?= v2.12.2
OUTPUT         ?= harbor-zcompute.qcow2
DISK_SIZE      ?= 8G
ACCELERATOR    ?= kvm
BUILD_KEY      := $(CURDIR)/packer/.build-key/id

.PHONY: build check clean key

# Fresh SSH key for the build VM on every run
key:
	mkdir -p "$$(dirname "$(BUILD_KEY)")"
	rm -f "$(BUILD_KEY)" "$(BUILD_KEY).pub"
	ssh-keygen -q -t ed25519 -N '' -C harbor-packer-build -f "$(BUILD_KEY)"

build: key
	rm -rf packer/output
	cd packer && packer init harbor.pkr.hcl && \
	  packer build \
	    -var harbor_version=$(HARBOR_VERSION) \
	    -var disk_size=$(DISK_SIZE) \
	    -var output_name=$(OUTPUT) \
	    -var accelerator=$(ACCELERATOR) \
	    -var ssh_private_key_file="$(BUILD_KEY)" \
	    harbor.pkr.hcl
	rm -f "$(BUILD_KEY)" "$(BUILD_KEY).pub"
	@echo "image: packer/output/$(OUTPUT)"

check: key
	cd packer && packer init harbor.pkr.hcl && \
	  packer validate -var ssh_private_key_file="$(BUILD_KEY)" harbor.pkr.hcl
	rm -f "$(BUILD_KEY)" "$(BUILD_KEY).pub"
	for f in packer/scripts/provision.sh bootstrap/firstboot.sh bootstrap/harbor-start.sh; do bash -n "$$f" || exit 1; done
	@echo "OK"

clean:
	rm -rf packer/output packer/.build-key
