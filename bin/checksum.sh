#!/bin/bash
#
# Prints the SHA-256 checksums of the ECC application in the image of this version, for amd64
# and arm64, to compare with the ones in README.md.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

usage() {
    ui_help checksum <<'EOF'
Usage: ./bin/checksum.sh [--lang xx] [-h|--help]

Prints the SHA-256 checksums of the ECC application in the image of this version
(CORE_VERSION in .env), for linux/amd64 and linux/arm64, to compare with the
ones in README.md. It first runs multiarch/qemu-user-static (a privileged
container), so that this server can read the arm64 image too.

Options:
  --lang xx    Language of the messages: en, ro, ru, uk (the saved one: ./bin/lang.sh).
  -h, --help   Show this help and exit.
EOF
}

# Every argument is read before anything runs: --help only shows this help.
while [ $# -gt 0 ]; do
    case "$1" in
        --lang)
            shift
            [ $# -gt 0 ] && shift
            ;;
        --lang=*) shift ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            bad 'Unknown argument: %s' "$1"
            usage
            exit 64
            ;;
    esac
done

if ! docker run --rm --privileged multiarch/qemu-user-static --reset -p yes &>/dev/null; then
    die 'Could not run multiarch/qemu-user-static (it is needed to read the arm64 image).'
fi

# The two lines below are data, compared with the README: printed as they are.
amd64_output=$(docker run --rm --platform linux/amd64 "${REGISTRY_DOMAIN}/${CORE_VERSION}" cat /ecc/ecc.sha256 2>/dev/null)
echo "LINUX/AMD64: $amd64_output"

arm64_output=$(docker run --rm --platform linux/arm64 "${REGISTRY_DOMAIN}/${CORE_VERSION}" cat /ecc/ecc.sha256 2>/dev/null)
echo "LINUX/ARM64: $arm64_output"
