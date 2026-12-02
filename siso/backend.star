# -*- bazel-starlark -*-
"""Siso backend config for cef-distro's cache-only REAPI backend.

Copied over build/config/siso/backend_config/backend.star when
CEF_SISO_REAPI_ADDRESS is set (scripts/build.ps1). The backend only stores
action results and never executes, so these properties only become part of
each action's cache key; they name no real worker or container image.
"""

load("@builtin//struct.star", "module")

def __platform_properties(ctx):
    properties = {
        "OSFamily": "Linux",
        "container-image": "docker://cef-distro.invalid/cache-only:1",
    }
    return {
        "default": properties,
        "large": properties,
    }

backend = module(
    "backend",
    platform_properties = __platform_properties,
)
