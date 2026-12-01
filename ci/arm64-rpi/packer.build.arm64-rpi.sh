#!/bin/bash -e

# set vars
echo "# Setting the variables: $*"
source ../set_variables.sh
set_variables "$@"
read -r -a build_vars <<< "$vars"
if [[ " $vars " != *' -var image_link='* ]]; then
  image=$(bash ./verify-base-image.sh "$PWD/.packer-verified") || exit 1
  build_vars+=(-var "image_link=file:///build/${image#"$PWD/"}")
fi

# build the image in docker
echo -e "\nBuild the image..."
# The Ubuntu 24.04 image provides e2fsprogs with orphan_file support.
# https://github.com/mkaczanowski/packer-plugin-builder-arm/blob/a008b9d7857a249218bd20ed7afcf197be87c509/docker/Dockerfile
docker run --rm --privileged -v /dev:/dev -v "$PWD:/build" \
  mkaczanowski/packer-builder-arm@sha256:10ab5776e48a46c53b9791ae8a0d67229a1de312c37769b67b25ab453574b79f \
  build "${build_vars[@]}" build.arm64-rpi.pkr.hcl
