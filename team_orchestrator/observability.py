"""Shared LangSmith observability helpers for LangGraph workflows."""

from __future__ import annotations

import functools
import os
from typing import Any, Callable, Dict, Optional

from langsmith import traceable as _langsmith_traceable

_TRUE_VALUES = {"1", "true", "t", "yes", "y", "on"}
_FALSE_VALUES = {"0", "false", "f", "no", "n", "off"}


def _env_truthy(name: str) -> bool:
    return os.getenv(name, "").strip().lower() in _TRUE_VALUES


def langsmith_enabled() -> bool:
    """Return whether LangSmith tracing should be active."""
    value = os.getenv("LANGSMITH_TRACING", os.getenv("LANGCHAIN_TRACING_V2", "true"))
    return value.strip().lower() not in _FALSE_VALUES


def langsmith_redact_content() -> bool:
    """Return whether traced custom tool spans should avoid raw payloads."""
    return _env_truthy("LANGSMITH_REDACT_CONTENT")


def workflow_trace_config(
    workflow_name: str,
    session_id: str,
    surface: str,
    phase: Optional[str] = None,
    metadata: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """Build a consistent LangGraph/LangSmith RunnableConfig.

    The `configurable.thread_id` field is preserved for LangGraph checkpointing
    and session isolation. The remaining fields are consumed by LangSmith when
    tracing is enabled and are harmless metadata otherwise.
    """
    workflow = workflow_name.strip().lower()
    run_metadata: Dict[str, Any] = {
        "workflow": workflow,
        "session_id": session_id,
        "surface": surface,
    }
    if phase:
        run_metadata["phase"] = phase
    if metadata:
        run_metadata.update(metadata)

    tags = [workflow, surface]
    if phase:
        tags.append(phase)

    return {
        "configurable": {"thread_id": session_id},
        "run_name": f"{workflow}.workflow.{surface}",
        "tags": tags,
        "metadata": run_metadata,
    }


def summarize_for_trace(value: Any) -> Any:
    """Summarize a value without retaining bulky or sensitive content."""
    if value is None or isinstance(value, (bool, int, float)):
        return value
    if isinstance(value, str):
        return {"type": "str", "length": len(value)}
    if isinstance(value, list):
        return {"type": "list", "count": len(value), "ids": _first_ids(value)}
    if isinstance(value, tuple):
        return {"type": "tuple", "count": len(value)}
    if isinstance(value, dict):
        return {
            "type": "dict",
            "keys": sorted(str(key) for key in value.keys()),
            "count": len(value),
        }
    if hasattr(value, "success"):
        summary = {
            "type": value.__class__.__name__,
            "success": getattr(value, "success", None),
            "message": getattr(value, "message", None),
            "error": getattr(value, "error", None),
        }
        data = getattr(value, "data", None)
        summary["data"] = summarize_for_trace(data)
        return summary
    if hasattr(value, "__dict__"):
        return {"type": value.__class__.__name__, "fields": sorted(value.__dict__.keys())}
    return {"type": value.__class__.__name__}


def traceable_tool(name: str) -> Callable[[Callable[..., Any]], Callable[..., Any]]:
    """Decorate a custom helper as a required LangSmith tool span."""
    def decorator(func: Callable[..., Any]) -> Callable[..., Any]:
        traced_func = _decorate_with_langsmith(func, name)

        @functools.wraps(func)
        def wrapper(*args: Any, **kwargs: Any) -> Any:
            if langsmith_redact_content():
                result = func(*args, **kwargs)
                _record_redacted_tool_span(name, result)
                return result
            return traced_func(*args, **kwargs)

        return wrapper

    return decorator


def _decorate_with_langsmith(func: Callable[..., Any], name: str) -> Callable[..., Any]:
    return _langsmith_traceable(name=name, run_type="tool")(func)


def _record_redacted_tool_span(name: str, result: Any) -> None:
    def _redacted_tool_result(tool_name: str, output_summary: Any) -> Any:
        return {
            "tool": tool_name,
            "redacted": True,
            "output": output_summary,
        }

    traced_summary = _decorate_with_langsmith(_redacted_tool_result, name)
    traced_summary(name, summarize_for_trace(result))


def _first_ids(items: list) -> list:
    ids = []
    for item in items[:10]:
        if isinstance(item, dict) and "id" in item:
            ids.append(item["id"])
        elif hasattr(item, "id"):
            ids.append(getattr(item, "id"))
    return ids
