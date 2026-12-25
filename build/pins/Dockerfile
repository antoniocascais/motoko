# Never built. Single source of truth for every container image the Makefile
# and release workflow use, kept in one Dockerfile so Dependabot's docker
# ecosystem can bump tag and digest together. One FROM per role; the role is
# the AS name and the Makefile looks it up by it.
#
# go:    toolchain for build/test. The release workflow derives its Go version
#        from this tag, so shipped binaries match what `make scan` scanned.
# lint:  golangci-lint.
# trivy: vulnerability scanner (`make scan`). Digest-pinned because scanner
#        releases have been compromised before; a retagged image must not slip in.
# apt:   must stay on the golden image's Debian major (bookworm) so `make test-apt`
#        exercises the same apt; dependabot.yml ignores newer majors.
FROM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS go
FROM golangci/golangci-lint:v2.16.0@sha256:8e228091f8898f4c47250baee41ec2a45efe3a4e8d34872a3d041b05ce86ff93 AS lint
FROM aquasec/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36 AS trivy
FROM debian:12-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c AS apt
