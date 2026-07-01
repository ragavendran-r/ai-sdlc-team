"""Tests for shared LangSmith observability helpers."""

from team_orchestrator.observability import (
    langsmith_enabled,
    langsmith_redact_content,
    summarize_for_trace,
    workflow_trace_config,
)


def test_workflow_trace_config_preserves_thread_id_and_metadata():
    config = workflow_trace_config(
        "po",
        "session-123",
        "web",
        phase="approve",
        metadata={"source_type": "meeting_notes"},
    )

    assert config["configurable"] == {"thread_id": "session-123"}
    assert config["run_name"] == "po.workflow.web"
    assert config["tags"] == ["po", "web", "approve"]
    assert config["metadata"] == {
        "workflow": "po",
        "session_id": "session-123",
        "surface": "web",
        "phase": "approve",
        "source_type": "meeting_notes",
    }


def test_workflow_trace_config_handles_missing_optional_metadata():
    config = workflow_trace_config("frontend", "abc", "cli")

    assert config["configurable"]["thread_id"] == "abc"
    assert config["run_name"] == "frontend.workflow.cli"
    assert config["tags"] == ["frontend", "cli"]
    assert config["metadata"] == {
        "workflow": "frontend",
        "session_id": "abc",
        "surface": "cli",
    }


def test_langsmith_tracing_defaults_to_enabled(monkeypatch):
    monkeypatch.delenv("LANGSMITH_TRACING", raising=False)
    monkeypatch.delenv("LANGCHAIN_TRACING_V2", raising=False)
    monkeypatch.delenv("LANGSMITH_REDACT_CONTENT", raising=False)

    assert langsmith_enabled()
    assert not langsmith_redact_content()

    monkeypatch.setenv("LANGSMITH_TRACING", "false")
    assert not langsmith_enabled()

    monkeypatch.setenv("LANGSMITH_TRACING", "true")
    monkeypatch.setenv("LANGSMITH_REDACT_CONTENT", "1")

    assert langsmith_enabled()
    assert langsmith_redact_content()


def test_summarize_for_trace_avoids_raw_content():
    summary = summarize_for_trace(
        {
            "prompt": "sensitive stakeholder notes",
            "stories": [{"id": "US-001", "title": "Login"}],
        }
    )

    assert summary == {"type": "dict", "keys": ["prompt", "stories"], "count": 2}


def test_traceable_tool_preserves_tool_result_type(monkeypatch):
    monkeypatch.setenv("LANGSMITH_TRACING", "false")

    from po_agent_workspace.agents.tools import (
        RequirementsStructuringTool,
        ToolResult,
    )

    result = RequirementsStructuringTool.extract_requirements("Need login")

    assert isinstance(result, ToolResult)
    assert result.success is True
    assert "structured" in result.data
