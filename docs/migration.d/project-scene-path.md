## sim_runtime: path of any scene of a project

`project_scene_path` replaces `project_first_scene_path`. It takes the name of the scene and returns `None` if the manifest does not list it. An empty name is the first scene. Only a host that opens projects has to change. Project systems call `sim_change_scene`.

Before:

```mojo
var path = project_first_scene_path(spec)
```

After:

```mojo
var path = project_scene_path(spec, StringSpan("").as_bytes()).value().copy()
```

Rebuild project systems, because the layout that they share with the host changed.
