#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any


DEFAULT_PROJECT_NAME = "Noble Card Boundary"
DEFAULT_PROJECT_ID = "noble-card-boundary"
DEFAULT_ANNOTATION_GROUP = "outer-card"


def load_local_env() -> None:
    path = Path(__file__).resolve().parents[1] / ".env.local"
    if not path.is_file():
        return
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        os.environ.setdefault(key.strip(), value.strip().strip('"').strip("'"))


def request_json(url: str, *, method: str = "GET", payload: dict[str, Any] | None = None) -> dict[str, Any]:
    data = None if payload is None else json.dumps(payload).encode("utf-8")
    request = urllib.request.Request(
        url,
        data=data,
        method=method,
        headers={"Content-Type": "application/json"} if data is not None else {},
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.loads(response.read().decode("utf-8"))


def api_url(path: str, api_key: str) -> str:
    return f"https://api.roboflow.com/{path.lstrip('/')}?" + urllib.parse.urlencode({"api_key": api_key})


def workspace_id(api_key: str) -> str:
    data = request_json(api_url("", api_key))
    workspace = data.get("workspace")
    if not isinstance(workspace, str) or not workspace:
        raise RuntimeError("Roboflow API key authenticated but did not return a workspace id.")
    return workspace


def workspace_projects(api_key: str, workspace: str) -> list[dict[str, Any]]:
    data = request_json(api_url(workspace, api_key))
    workspace_data = data.get("workspace", {})
    projects = workspace_data.get("projects", [])
    return [item for item in projects if isinstance(item, dict)]


def project_versions(api_key: str, workspace: str, project_id: str) -> list[Any]:
    data = request_json(api_url(f"{workspace}/{project_id}", api_key))
    versions = data.get("versions", [])
    return versions if isinstance(versions, list) else []


def create_project(api_key: str, workspace: str, name: str, annotation_group: str) -> dict[str, Any]:
    payload = {
        "name": name,
        "type": "instance-segmentation",
        "annotation": annotation_group,
        "license": "Private",
    }
    return request_json(api_url(f"{workspace}/projects", api_key), method="POST", payload=payload)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Prepare/check the Roboflow project used by Noble card boundary refinement.")
    parser.add_argument("--project-id", default=os.getenv("NOBLE_ROBOFLOW_DATASET_ID", DEFAULT_PROJECT_ID))
    parser.add_argument("--project-name", default=DEFAULT_PROJECT_NAME)
    parser.add_argument("--annotation-group", default=DEFAULT_ANNOTATION_GROUP)
    parser.add_argument("--create", action="store_true", help="Create the project if it does not exist.")
    parser.add_argument("--require-trained-version", action="store_true", help="Exit non-zero until at least one version exists.")
    args = parser.parse_args(argv)

    load_local_env()
    api_key = os.getenv("NOBLE_ROBOFLOW_API_KEY", "").strip() or os.getenv("NOBLE_SEGMENTATION_API_KEY", "").strip()
    if not api_key:
        print("NOBLE_ROBOFLOW_API_KEY is not configured.", file=sys.stderr)
        return 2

    try:
        workspace = workspace_id(api_key)
        projects = workspace_projects(api_key, workspace)
        target = next((project for project in projects if str(project.get("id", "")).endswith(f"/{args.project_id}")), None)
        if target is None and args.create:
            target = create_project(api_key, workspace, args.project_name, args.annotation_group)
        if target is None:
            print(json.dumps({"workspace": workspace, "project": None, "created": False}, indent=2))
            return 1

        versions = project_versions(api_key, workspace, args.project_id)
        summary = {
            "workspace": workspace,
            "projectID": args.project_id,
            "project": {
                "id": target.get("id"),
                "name": target.get("name"),
                "type": target.get("type"),
                "annotation": target.get("annotation"),
                "images": target.get("images"),
            },
            "versionCount": len(versions),
            "versions": versions,
            "readyForInference": len(versions) > 0,
        }
        print(json.dumps(summary, indent=2, sort_keys=True))
        if args.require_trained_version and not versions:
            return 1
        return 0
    except urllib.error.HTTPError as error:
        print(error.read().decode("utf-8", errors="replace"), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
