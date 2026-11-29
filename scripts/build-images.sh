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
# A GitHub runner starts with no images, so without a cache every run rebuilds every layer. With
# CACHE on (the default) podman reads and writes each image's layers to <registry>/<name>-cache on
# the registry the images are pushed to (`--cache-from`/`--cache-to`), keyed by the Dockerfile
# step and its inputs, so a later run, from any branch, reuses every layer whose inputs didn't
# change. The cache never fails a build: no podman support, no credentials, an unverified-TLS
# registry, a failed login or a cache error during the build each mean an ordinary build.

CACHE_ON=0
CACHE_LOGGED_IN=0
CACHE_TMP=""

cache_setup() {
    case "${CACHE:-true}" in
        false|False|FALSE|0|no|off)
            echo "Layer cache: off (cache: ${CACHE})"
            return 0 ;;
    esac
    if ! command -v podman >/dev/null 2>&1; then
        echo "Layer cache: off (podman isn't installed; the docker build has no registry cache)"
        return 0
    fi
    if [ -z "$REGISTRY_ADDRESS" ] || [ -z "$REGISTRY_USERNAME" ] || [ -z "$REGISTRY_PASSWORD" ]; then
        echo "Layer cache: off (no registry credentials)"
        return 0
    fi
    if ! podman build --help 2>/dev/null | grep -q -- '--cache-to'; then
        echo "Layer cache: off ($(podman --version 2>/dev/null || echo podman) has no --cache-to; podman 4.2 or later has it)"
        return 0
    fi
    case "${REGISTRY_TLS_VERIFY:-true}" in
        false|False|FALSE|0|no|off)
            # A cache push can't be told to skip TLS verification for one registry alone, and
            # skipping it for the whole build would cover the base-image pulls too.
            echo "Layer cache: off (registry-tls-verify is false)"
            return 0 ;;
    esac
    # The build reads and writes the cache with the login's credentials, which (unlike --creds)
    # go only to this registry, not to the registries base images come from.
    if ! podman login --get-login "$REGISTRY_ADDRESS" >/dev/null 2>&1; then
        if printf '%s' "$REGISTRY_PASSWORD" | podman login -u "$REGISTRY_USERNAME" \
            --password-stdin "$REGISTRY_ADDRESS" >/dev/null 2>&1; then
            CACHE_LOGGED_IN=1
        else
            echo "Layer cache: off (couldn't log in to $REGISTRY_ADDRESS)"
            return 0
        fi
    fi
    CACHE_TMP=$(mktemp -d)
    CACHE_ON=1
    echo "Layer cache: on, at $REGISTRY_ADDRESS/<image>-cache"
}

cache_teardown() {
    if [ "$CACHE_LOGGED_IN" = 1 ]; then
        podman logout "$REGISTRY_ADDRESS" >/dev/null 2>&1 || true
    fi
    if [ -n "$CACHE_TMP" ]; then
        rm -rf "$CACHE_TMP"
    fi
}

# $1 is the MANIFEST image as written. The cache repository is named after the image without its
# tag or branch suffix, so every branch and tag of one image shares it: entries are keyed by
# content, so sharing never mixes builds up.
cache_ref() {
    printf '%s/%s-cache' "$REGISTRY_ADDRESS" "$(image_name "$1")"
}

# podman build, with the layer cache when it's on. $1 the MANIFEST image as written, $2 the tag
# to build, $3 the Dockerfile, $4 the context. A build that fails on a cache error (a pull or push
# of a cache layer) is run again without the cache, and the cache stays off for the rest of the
# run; any other failure is the build's own and fails it.
podman_build() {
    local ref log rc reused
    if [ "$CACHE_ON" != 1 ]; then
        podman build -t "$2" -f "$3" "$4"
        return $?
    fi
    ref=$(cache_ref "$1")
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
        CACHE_ON=0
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
