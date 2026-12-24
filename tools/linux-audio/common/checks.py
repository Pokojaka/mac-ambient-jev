from __future__ import annotations

import shutil
from dataclasses import dataclass
from enum import Enum


class Status(str, Enum):
    PASS = "PASS"
    FAIL = "FAIL"
    SKIPPED_MISSING_DEPENDENCY = "SKIPPED_MISSING_DEPENDENCY"


@dataclass(frozen=True)
class CheckResult:
    name: str
    status: Status
    detail: str | None = None
    item: str | None = None
    model: str | None = None
    revision: str | None = None

    def to_dict(self) -> dict:
        optional = {
            "item": self.item,
            "model": self.model,
            "revision": self.revision,
            "detail": self.detail,
        }
        return {
            "name": self.name,
            "status": self.status.value,
            **{key: value for key, value in optional.items() if value},
        }


def summarize(checks: list[CheckResult]) -> tuple[Status, int]:
    statuses = {check.status for check in checks}
    if Status.FAIL in statuses:
        return Status.FAIL, 1
    if Status.SKIPPED_MISSING_DEPENDENCY in statuses:
        return Status.SKIPPED_MISSING_DEPENDENCY, 2
    return Status.PASS, 0


def executable_check(name: str) -> CheckResult:
    if shutil.which(name) is None:
        return CheckResult(
            name, Status.SKIPPED_MISSING_DEPENDENCY, f"Executable {name!r} is not installed"
        )
    return CheckResult(name, Status.PASS)
