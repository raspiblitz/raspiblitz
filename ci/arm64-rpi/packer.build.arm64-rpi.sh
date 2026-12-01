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
# from https://hub.docker.com/r/mkaczanowski/packer-builder-arm/tags
docker run --rm --privileged -v /dev:/dev -v "$PWD:/build" \
  mkaczanowski/packer-builder-arm@sha256:0ff8ce0cf33e37be6c351c8bcb2643835c7f3525b7f591808b91c04238d45695 \
  build "${build_vars[@]}" build.arm64-rpi.pkr.hcl
