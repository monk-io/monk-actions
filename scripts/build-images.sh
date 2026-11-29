#!/bin/sh
# Image building utility script - builds all images from MANIFEST

# Path to the manifest parser. Defaults to the action-bundled location;
# callers may override PARSE_MANIFEST for local testing.
PARSE_MANIFEST="${PARSE_MANIFEST:-/opt/monk-actions/scripts/parse-manifest.sh}"

# With IMAGE_SUFFIX set (cluster capsules, which share one registry) each image is pushed as
# <tag>-<suffix>, and deploy points the templates at it.
. "$(dirname "$0")/image-tag.sh"

# Validate MANIFEST exists
if [ ! -f "MANIFEST" ]; then
    echo "Error: MANIFEST file not found"
    exit 1
fi

echo "Building all images from MANIFEST..."

# Get all images from MANIFEST
images=$("$PARSE_MANIFEST" get-images)
if [ -z "$images" ]; then
    echo "No images found in MANIFEST, skipping build"
    exit 0
fi

# Validate registry credentials for pushing
if [ -z "$REGISTRY_ADDRESS" ] || [ -z "$REGISTRY_USERNAME" ] || [ -z "$REGISTRY_PASSWORD" ]; then
    echo "Warning: Missing registry credentials - images will be built but not pushed"
    echo "Required: REGISTRY_ADDRESS, REGISTRY_USERNAME, REGISTRY_PASSWORD"
fi

# ── Layer cache ──────────────────────────────────────────────────────────────────────────────
# A GitHub runner starts with no images, so without a cache every run rebuilds every layer.
#
# CACHE=true (default) or gha: on GitHub Actions, build with docker buildx and keep the layers in
# the GitHub Actions cache (`type=gha`, one scope per image, mode=max so build stages are kept
# too), pushing the image to the registry as before. The cache lives on GitHub's side, next to the
# runner, so reading and writing it is fast, and it outlives the capsule. It needs the buildx
# builder and the runtime cache variables the action's earlier steps set up (MONK_BUILDX_BUILDER,
# GHA_RUNTIME_FILE); without them the build is an ordinary podman build.
#
# CACHE=registry: podman keeps the cache on the registry the images are pushed to
# (<registry>/<name>-cache, --cache-from/--cache-to). For runners without the GitHub cache. Slower
# than gha on a remote registry: buildah pushes a cache entry for every step it didn't pull.
#
# CACHE=false: no cache.
#
# The cache never fails a build. A cache that can't be set up means an ordinary build, with a line
# saying why; a buildx build that fails on anything but the Dockerfile itself (the builder, the
# cache, the push) is built and pushed again with podman.

CACHE_MODE=off
CACHE_LOGGED_IN=0
CACHE_TMP=""

is_false() {
    case "$1" in false|False|FALSE|0|no|off) return 0 ;; *) return 1 ;; esac
}

# Sets up the GitHub Actions cache through buildx. Fails, with the reason on stdout, when it can't.
gha_setup() {
    local docker_dir auth
    command -v docker >/dev/null 2>&1 || { echo "docker isn't installed"; return 1; }
    [ -n "${MONK_BUILDX_BUILDER:-}" ] || { echo "no buildx builder (setup-buildx didn't run or failed)"; return 1; }
    docker buildx inspect "$MONK_BUILDX_BUILDER" >/dev/null 2>&1 || { echo "buildx builder $MONK_BUILDX_BUILDER isn't usable"; return 1; }
    [ -n "${GHA_RUNTIME_FILE:-}" ] && [ -f "$GHA_RUNTIME_FILE" ] || { echo "not running on GitHub Actions (no runtime cache variables)"; return 1; }
    # export lines for buildx, which reads them for type=gha
    # shellcheck disable=SC1090
    . "$GHA_RUNTIME_FILE"
    rm -f "$GHA_RUNTIME_FILE"
    [ -n "${ACTIONS_RUNTIME_TOKEN:-}" ] && [ -n "${ACTIONS_CACHE_URL:-}${ACTIONS_RESULTS_URL:-}" ] ||
        { echo "the GitHub cache service isn't available to this job"; return 1; }
    if [ -z "$REGISTRY_ADDRESS" ] || [ -z "$REGISTRY_USERNAME" ] || [ -z "$REGISTRY_PASSWORD" ]; then
        echo "no registry credentials to push with"; return 1
    fi
    command -v jq >/dev/null 2>&1 || { echo "jq isn't installed"; return 1; }
    # buildx pushes with the docker client's credentials. They go in a config of this run's own
    # (no `docker login`, so nothing is left behind on the runner, and no daemon TLS setting is
    # needed), next to the runner's existing logins and buildx builders.
    docker_dir="${DOCKER_CONFIG:-$HOME/.docker}"
    CACHE_TMP=$(mktemp -d)
    mkdir -p "$CACHE_TMP/docker"
    [ -d "$docker_dir/buildx" ] && ln -s "$docker_dir/buildx" "$CACHE_TMP/docker/buildx"
    auth=$(printf '%s:%s' "$REGISTRY_USERNAME" "$REGISTRY_PASSWORD" | base64 | tr -d '\n')
    { cat "$docker_dir/config.json" 2>/dev/null || echo '{}'; } |
        jq --arg r "$REGISTRY_ADDRESS" --arg a "$auth" '.auths[$r] = {auth: $a}' > "$CACHE_TMP/docker/config.json" ||
        { echo "couldn't write the docker credentials"; return 1; }
    chmod 600 "$CACHE_TMP/docker/config.json"
    return 0
}

# Sets up the podman registry cache. Fails, with the reason on stdout, when it can't.
registry_cache_setup() {
    command -v podman >/dev/null 2>&1 || { echo "podman isn't installed"; return 1; }
    if [ -z "$REGISTRY_ADDRESS" ] || [ -z "$REGISTRY_USERNAME" ] || [ -z "$REGISTRY_PASSWORD" ]; then
        echo "no registry credentials"; return 1
    fi
    podman build --help 2>/dev/null | grep -q -- '--cache-to' ||
        { echo "$(podman --version 2>/dev/null || echo podman) has no --cache-to; podman 4.2 or later has it"; return 1; }
    # A cache push can't be told to skip TLS verification for one registry alone, and skipping it
    # for the whole build would cover the base-image pulls too.
    if is_false "${REGISTRY_TLS_VERIFY:-true}"; then echo "registry-tls-verify is false"; return 1; fi
    # The build reads and writes the cache with the login's credentials, which (unlike --creds) go
    # only to this registry, not to the registries base images come from.
    if ! podman login --get-login "$REGISTRY_ADDRESS" >/dev/null 2>&1; then
        printf '%s' "$REGISTRY_PASSWORD" | podman login -u "$REGISTRY_USERNAME" --password-stdin \
            "$REGISTRY_ADDRESS" >/dev/null 2>&1 || { echo "couldn't log in to $REGISTRY_ADDRESS"; return 1; }
        CACHE_LOGGED_IN=1
    fi
    CACHE_TMP=$(mktemp -d)
    return 0
}

cache_setup() {
    local why
    if is_false "${CACHE:-true}"; then
        echo "Layer cache: off (cache: ${CACHE})"
        return 0
    fi
    # The setup functions keep state (credentials, a temp dir, the runtime variables), so they run
    # in this shell, not in $(...); the reason they give for not setting up goes through a file.
    why="${TMPDIR:-/tmp}/monk-cache-why.$$"
    case "${CACHE:-true}" in
        registry)
            if registry_cache_setup > "$why"; then
                CACHE_MODE=registry
                echo "Layer cache: on, podman, at $REGISTRY_ADDRESS/<image>-cache"
            else
                echo "Layer cache: off ($(cat "$why"))"
            fi ;;
        *)
            if gha_setup > "$why"; then
                CACHE_MODE=gha
                echo "Layer cache: on, GitHub Actions cache (buildx, scope per image)"
            else
                echo "Layer cache: off ($(cat "$why"))"
            fi ;;
    esac
    rm -f "$why"
}

cache_teardown() {
    [ -n "${GHA_RUNTIME_FILE:-}" ] && rm -f "$GHA_RUNTIME_FILE"
    if [ "$CACHE_LOGGED_IN" = 1 ]; then
        podman logout "$REGISTRY_ADDRESS" >/dev/null 2>&1 || true
    fi
    if [ -n "$CACHE_TMP" ]; then
        rm -rf "$CACHE_TMP"
    fi
}

# $1 is the MANIFEST image as written. Its name without the tag or branch suffix: every branch and
# tag of one image shares a cache (entries are keyed by content, so sharing never mixes builds up).
cache_name() {
    image_name "$1" | tr '/:' '__'
}

# buildx build and push with the GitHub Actions cache. $1 the MANIFEST image as written, $2 the tag
# to push, $3 the Dockerfile, $4 the context. Returns 0 when built and pushed, 1 when the
# Dockerfile itself failed (a step, a missing file), 2 when the failure was anything else and the
# image should be built with podman instead.
gha_build() {
    local scope log rc cached
    scope=$(cache_name "$1")
    log="$CACHE_TMP/build.log"
    rc="$CACHE_TMP/build.rc"
    echo "Layer cache: GitHub Actions cache, scope $scope"
    # --provenance/--sbom off and Docker media types: push a plain Docker image manifest, as the
    # podman build did, not an OCI index with attestations.
    { DOCKER_CONFIG="$CACHE_TMP/docker" docker buildx build --builder "$MONK_BUILDX_BUILDER" --progress=plain \
        --provenance=false --sbom=false \
        --cache-from "type=gha,scope=$scope" \
        --cache-to "type=gha,mode=max,scope=$scope,ignore-error=true" \
        --output "type=image,name=$REGISTRY_ADDRESS/$2,push=true,oci-mediatypes=false" \
        -f "$3" "$4"; echo $? > "$rc"; } 2>&1 | tee "$log"
    if [ "$(cat "$rc")" = 0 ]; then
        cached=$(grep -cE '^#[0-9]+ CACHED' "$log" || true)
        echo "Layer cache: reused $cached step(s) for $2"
        return 0
    fi
    if grep -qE 'did not complete successfully|failed to compute cache key|dockerfile parse error|failed to parse dockerfile|failed to read dockerfile' "$log"; then
        return 1
    fi
    echo "::warning::buildx couldn't build or push $2 (not a Dockerfile error); building it with podman instead, and the GitHub cache stays off for the rest of this run"
    CACHE_MODE=off
    return 2
}

# podman build, with the registry cache when it's on. $1 the MANIFEST image as written, $2 the tag
# to build, $3 the Dockerfile, $4 the context. A build that fails on a cache error (a pull or push
# of a cache layer) is run again without the cache, and the cache stays off for the rest of the
# run; any other failure is the build's own and fails it.
podman_build() {
    local ref log rc reused
    if [ "$CACHE_MODE" != registry ]; then
        podman build -t "$2" -f "$3" "$4"
        return $?
    fi
    ref="$REGISTRY_ADDRESS/$(cache_name "$1")-cache"
    log="$CACHE_TMP/build.log"
    rc="$CACHE_TMP/build.rc"
    echo "Layer cache: $ref"
    { podman build --layers --cache-from "$ref" --cache-to "$ref" -t "$2" -f "$3" "$4"; echo $? > "$rc"; } 2>&1 | tee "$log"
    if [ "$(cat "$rc")" = 0 ]; then
        reused=$(grep -c '^--> Using cache' "$log" || true)
        echo "Layer cache: reused $reused layer(s) for $2"
        return 0
    fi
    if grep -qE 'failed (pushing|pulling) cache' "$log"; then
        echo "::warning::Layer cache error for $2; building it again without the cache, which stays off for the rest of this run"
        CACHE_MODE=off
        podman build -t "$2" -f "$3" "$4"
        return $?
    fi
    return 1
}

# Function to build a single image
build_image() {
    local IMAGE_TAG="$1"
    echo "=== Building image: $IMAGE_TAG ==="

    # Get image details from MANIFEST
    IMAGE_DETAILS=$("$PARSE_MANIFEST" get-image-details "$IMAGE_TAG")
    if [ -z "$IMAGE_DETAILS" ]; then
        echo "Error: Could not find image details for $IMAGE_TAG in MANIFEST"
        return 1
    fi

    # Parse the details
    eval "$IMAGE_DETAILS"

    if [ -z "$source" ] || [ -z "$dockerfile" ]; then
        echo "Error: Missing source or dockerfile for image $IMAGE_TAG"
        echo "Source: $source"
        echo "Dockerfile: $dockerfile"
        return 1
    fi

    if [ -n "$IMAGE_SUFFIX" ]; then
        if branch_tag=$(branch_image_tag "$tag" "$IMAGE_SUFFIX"); then
            tag="$branch_tag"
        else
            echo "Warning: image $tag can't get a branch tag (digest, or a tag longer than 128 characters); pushing it as written"
        fi
    fi

    echo "Building image $tag from source: $source, dockerfile: $dockerfile"

    # Construct full paths
    DOCKERFILE_PATH="$source/$dockerfile"
    BUILD_CONTEXT="$source"

    # Verify files exist
    if [ ! -f "$DOCKERFILE_PATH" ]; then
        echo "Error: Dockerfile not found at $DOCKERFILE_PATH"
        return 1
    fi

    if [ ! -d "$BUILD_CONTEXT" ]; then
        echo "Error: Build context directory not found at $BUILD_CONTEXT"
        return 1
    fi

    echo "Building with:"
    echo "  Tag: $tag"
    echo "  Dockerfile: $DOCKERFILE_PATH"
    echo "  Context: $BUILD_CONTEXT"

    # With the GitHub Actions cache, buildx builds and pushes in one go.
    if [ "$CACHE_MODE" = gha ] && [ -n "$REGISTRY_ADDRESS" ]; then
        gha_build "$IMAGE_TAG" "$tag" "$DOCKERFILE_PATH" "$BUILD_CONTEXT"
        case $? in
            0) echo "Successfully pushed $tag to $REGISTRY_ADDRESS"
               echo "Successfully built image: $tag"
               return 0 ;;
            1) return 1 ;;
        esac
    fi

    # Build using podman first (better insecure registry support), fallback to docker
    if command -v podman >/dev/null 2>&1; then
        echo "Using podman for build..."
        podman_build "$IMAGE_TAG" "$tag" "$DOCKERFILE_PATH" "$BUILD_CONTEXT" || return 1

        # Push to registry if credentials are provided
        if [ -n "$REGISTRY_ADDRESS" ] && [ -n "$REGISTRY_USERNAME" ] && [ -n "$REGISTRY_PASSWORD" ]; then
            echo "Tagging and pushing to registry $REGISTRY_ADDRESS..."
            podman tag "$tag" "$REGISTRY_ADDRESS/$tag"
            if podman push --tls-verify="${REGISTRY_TLS_VERIFY:-true}" --creds="$REGISTRY_USERNAME:$REGISTRY_PASSWORD" "$REGISTRY_ADDRESS/$tag"; then
                echo "Successfully pushed $tag to $REGISTRY_ADDRESS"
            else
                echo "Failed to push image to registry"
                return 1
            fi
        else
            echo "Skipping registry push - missing registry credentials"
        fi
    elif command -v docker >/dev/null 2>&1; then
        echo "Using docker for build (podman not available)..."
        docker build -t "$tag" -f "$DOCKERFILE_PATH" "$BUILD_CONTEXT"

        # Push to registry if credentials are provided
        if [ -n "$REGISTRY_ADDRESS" ] && [ -n "$REGISTRY_USERNAME" ] && [ -n "$REGISTRY_PASSWORD" ]; then
            echo "Logging into registry $REGISTRY_ADDRESS..."

            if echo "$REGISTRY_PASSWORD" | docker login "$REGISTRY_ADDRESS" -u "$REGISTRY_USERNAME" --password-stdin; then
                echo "Successfully logged into registry"

                echo "Tagging and pushing to registry..."
                if docker tag "$tag" "$REGISTRY_ADDRESS/$tag" && docker push "$REGISTRY_ADDRESS/$tag"; then
                    echo "Successfully pushed $tag to $REGISTRY_ADDRESS"
                else
                    echo "Failed to push image to registry"
                    echo "For insecure (HTTP) registries, consider installing podman in your CI/CD environment"
                    docker logout "$REGISTRY_ADDRESS" 2>/dev/null
                    return 1
                fi

                docker logout "$REGISTRY_ADDRESS"
            else
                echo "Failed to login to registry"
                echo "For insecure (HTTP) registries, consider installing podman in your CI/CD environment"
                return 1
            fi
        else
            echo "Skipping registry push - missing registry credentials"
        fi
    else
        echo "Error: Neither podman nor docker found. Please install one of them."
        return 1
    fi

    echo "Successfully built image: $tag"
}

# Build all images
cache_setup
trap cache_teardown EXIT
for image in $images; do
    if ! build_image "$image"; then
        echo "Failed to build image: $image"
        exit 1
    fi
    echo ""
done

echo "All images built successfully!"
