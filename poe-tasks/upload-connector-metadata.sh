#!/usr/bin/env bash
set -euo pipefail

# Uploads the metadata (+SBOM+spec cache) to GCS.
# Usage: ./poe-tasks/upload-connector-metadata.sh --name destination-bigquery [--pre-release] [--main-release]

source "${BASH_SOURCE%/*}/lib/util.sh"

source "${BASH_SOURCE%/*}/lib/parse_args.sh"
connector=$(get_only_connector)

spec_cache_bucket_base_uri="gs://io-airbyte-cloud-spec-cache/specs/"
metadata_bucket="prod-airbyte-cloud-connector-metadata-service"

syft_docker_image="anchore/syft:v1.6.0"
sbom_extension="spdx.json"

meta="${CONNECTORS_DIR}/${connector}/metadata.yaml"
doc="$(connector_docs_path $connector)"

docker_repository=$(yq -r '.data.dockerRepository' "$meta")
if test -z "$docker_repository" || test "$docker_repository" = "null"; then
  echo "Error: docker_repository missing in ${meta}" >&2
  exit 1
fi

# Figure out the tag that we're working on (i.e. handle the prerelease case)
base_tag=$(yq -r '.data.dockerImageTag' "$meta")
if test -z "$base_tag" || test "$base_tag" = "null"; then
  echo "Error: dockerImageTag missing in ${meta}" >&2
  exit 1
fi
if test "$publish_mode" = "main-release"; then
  docker_tag="$base_tag"
else
  docker_tag=$(generate_dev_tag "$base_tag")
fi

# Upload the specs to the spec cache
docker run "$docker_repository:$docker_tag" spec > spec.json
# TODO verify this env var
docker run --env DEPLOYMENT_MODE=CLOUD "$docker_repository:$docker_tag" spec > spec.cloud.json
gsutil cp spec.json "$spec_cache_bucket_base_uri/$docker_repository/$docker_tag/spec.json"
# Only upload spec.cloud.json if it's different from spec.json
# somewhat confusingly - `diff` returns true if the files are _identical_, so we need `! diff`.
if ! diff spec.json spec.cloud.json; then
  gsutil cp spec.cloud.json "$spec_cache_bucket_base_uri/$docker_repository/$docker_tag/spec.cloud.json"
fi

# TODO validate this output + gcs path
docker run \
  --volume $HOME/.docker/config.json:/config/config.json \
  --env DOCKER_CONFIG=/config \
  # Syft requires access to the docker daemon. We share the host's docker socket with the Syft container.
  # TODO verify this
  --volume /var/run/docker.sock:/var/run/docker.sock \
  # TODO figure out the with_exec thing
  $syft_docker_image \
  -o spdx-json > $sbom_extension
gsutil cp $sbom_extension gs://$metadata_bucket/sbom/$docker_repository/$docker_tag.$sbom_extension

# TODO validate this command
poetry run --directory $METADATA_SERVICE_PATH metadata_service upload "$meta" "$DOCS_ROOT/" $metadata_bucket
