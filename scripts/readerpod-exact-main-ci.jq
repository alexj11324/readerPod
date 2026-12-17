.workflow_runs | any(
  .head_sha == $sha and .path == $path and .head_branch == "main" and
  .event == "push" and .status == "completed" and .conclusion == "success"
)
