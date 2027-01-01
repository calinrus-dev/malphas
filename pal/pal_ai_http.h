#ifndef MALPHAS_PAL_AI_HTTP_H
#define MALPHAS_PAL_AI_HTTP_H

/* Internal POSIX HTTP / CLI worker dispatch included only by pal/pal_ai.c. */

static void ai_run_http_or_cli(
    MalphasAiRuntime* rt, const char* prompt, uint32_t provider_id,
    const char* model, const char* endpoint, const char* key_env,
    float temperature, uint32_t max_tokens, const char* scene_ctx
) {
    char raw_out[16384], parsed_text[AI_RESP_MAX];
    raw_out[0] = '\0'; parsed_text[0] = '\0';
    uint32_t p_tok = 0u, c_tok = 0u;
    int32_t rc = 0;

    static const char* SYS_PROMPT =
        "You are the Malphas Bilingual Engine AI Assistant with real-time scene, ECS, spatial vision, and project code control. "
        "Keep answers concise. To invoke an engine tool emit [[MALPHAS_TOOL:{\"tool\":\"NAME\",...}]]. "
        "Tools: open_project (path to folder), inspect_scene (optional limit 1-24, pass next_after as after until null, "
        "use nonzero parent_id with set_selection as entity_id), spatial_view, capture_viewport, spawn_entity, "
        "delete_entity, set_transform, set_rotation (pitch, yaw, roll in degrees), add_material, add_coverage, set_coverage, "
        "add_light, add_camera, add_environment, add_animation, add_collider (optional entity_id), "
        "add_cue (time in s, kind audio, vfx, gameplay or custom, name of a custom one, optional clip, value, weight, entity_id), "
        "inspect_entity (roles, components and field values), add_component and remove_component (component Joint, AcousticMaterial "
        "or one of the project), set_field (component, field, value) with kind of a Joint 0 fixed 1 distance 2 hinge 3 slider, its "
        "target_entity an ID or 0 for the ground, and material of an AcousticMaterial 0 metal 1 stone 2 wood 3 glass, "
        "bind_role and unbind_role (role, move is the player), "
        "set_scene_choice (field, integer value, optional entity_id) supports proj_kind 0 perspective 1 orthographic, "
        "shape of a collider 0 from the mesh 1 box 2 sphere 3 capsule 4 none, "
        "sky_mode 0 studio 1 atmosphere 2 dusk, tonemap_mode 0 AgX 1 ACES 2 neutral, "
        "set_scene_icons (enabled 0 or 1), set_inspector_section (section 0 all, 1 material, 2 light, 3 camera), "
        "set_material_preview (mode 0 studio, 1 albedo, 2 normal, 3 roughness), "
        "set_color (target albedo, emission or light, hex #RRGGBB), set_light (field, value), "
        "toggle_velocity, set_selection, set_visibility, set_camera, set_view_mode, set_theme, undo, redo, "
        "checkpoint_save, checkpoint_list, checkpoint_restore, play_toggle, new_scene, save_scene, load_scene, "
        "spawn_primitive (kind first, second, third, point, spot, directional, camera, group and optional x/y/z), "
        "read_file, write_file, list_files, file_history, file_rollback.";

    if (provider_id == MALPHAS_AI_PROV_CODEX || provider_id == MALPHAS_AI_PROV_CLAUDE_CODE) {
        char combined[10240];
        snprintf(combined, sizeof(combined), "%s\nLive scene: %s\nUser request: %s",
                 SYS_PROMPT, scene_ctx[0] ? scene_ctx : "{}", prompt);
        if (provider_id == MALPHAS_AI_PROV_CODEX) {
            char* argv[] = { "codex", "exec", "--skip-git-repo-check", combined, NULL };
            rc = run_child_capture(rt, argv, NULL, 0u, raw_out, sizeof(raw_out));
        } else {
            char* argv[] = { "claude", "-p", combined, NULL };
            rc = run_child_capture(rt, argv, NULL, 0u, raw_out, sizeof(raw_out));
        }
        if (rc == 127) {
            snprintf(parsed_text, sizeof(parsed_text), "%s CLI not found in PATH.",
                     provider_id == MALPHAS_AI_PROV_CODEX ? "codex" : "claude");
        } else if (rc != 0 && raw_out[0] == '\0') {
            snprintf(parsed_text, sizeof(parsed_text), "CLI exited with code %d.", rc);
        } else {
            snprintf(parsed_text, sizeof(parsed_text), "%s", raw_out);
            p_tok = (uint32_t)(strlen(combined) / 4u + 1u);
            c_tok = (uint32_t)(strlen(parsed_text) / 4u + 1u);
        }
    } else if (provider_id == MALPHAS_AI_PROV_ANTIGRAVITY) {
        snprintf(parsed_text, sizeof(parsed_text),
                 "Antigravity IPC Bridge LIVE at %s. Use `python3 scripts/malphas_ctl.py help-agent` from tmux or external agents.",
                 rt->ipc_path);
        p_tok = (uint32_t)(strlen(prompt) / 4u + 1u);
        c_tok = (uint32_t)(strlen(parsed_text) / 4u + 1u);
    } else {
        const char* api_key = (key_env && key_env[0]) ? getenv(key_env) : NULL;
        if ((!api_key || api_key[0] == '\0') && provider_id != MALPHAS_AI_PROV_OLLAMA) {
            snprintf(parsed_text, sizeof(parsed_text),
                     "Set %s in environment to call %s (or select Ollama / Codex / Claude Code / Antigravity IPC).",
                     (key_env && key_env[0]) ? key_env : "API_KEY", endpoint);
            pthread_mutex_lock(&rt->mu);
            ai_set_response_locked(rt, parsed_text, MALPHAS_AI_STATE_ERROR, 401u);
            pthread_mutex_unlock(&rt->mu);
            return;
        }
        if (pal_ai_has_unsafe_cfg_chars(endpoint) || pal_ai_has_unsafe_cfg_chars(api_key) ||
            (strncmp(endpoint, "https://", 8u) != 0 && strncmp(endpoint, "http://", 7u) != 0)) {
            pthread_mutex_lock(&rt->mu);
            ai_set_response_locked(rt, "Invalid HTTP/HTTPS endpoint or unsafe header characters.", MALPHAS_AI_STATE_ERROR, 400u);
            pthread_mutex_unlock(&rt->mu);
            return;
        }
        char body[16384];
        uint32_t pos = 0u, bcap = (uint32_t)sizeof(body);
        const int is_anth = (provider_id == MALPHAS_AI_PROV_ANTHROPIC);
        pos = pal_ai_json_append_str(body, bcap, pos, "{\"model\":\"");
        pos = pal_ai_json_append_escaped(body, bcap, pos, model, (uint32_t)strlen(model));
        pos += (uint32_t)snprintf(body + pos, (size_t)(bcap - pos),
            is_anth ? "\",\"max_tokens\":%u,\"temperature\":%.2f,\"system\":\""
                    : "\",\"max_tokens\":%u,\"temperature\":%.2f,\"messages\":[{\"role\":\"system\",\"content\":\"",
            max_tokens ? max_tokens : 1024u, (double)temperature);
        pos = pal_ai_json_append_escaped(body, bcap, pos, SYS_PROMPT, (uint32_t)strlen(SYS_PROMPT));
        pos = pal_ai_json_append_str(body, bcap, pos, " Live scene: ");
        pos = pal_ai_json_append_escaped(body, bcap, pos, scene_ctx, (uint32_t)strlen(scene_ctx));
        pos = pal_ai_json_append_str(body, bcap, pos, is_anth ? "\",\"messages\":[{\"role\":\"user\",\"content\":\"" : "\"},{\"role\":\"user\",\"content\":\"");
        pos = pal_ai_json_append_escaped(body, bcap, pos, prompt, (uint32_t)strlen(prompt));
        pos = pal_ai_json_append_str(body, bcap, pos, "\"}]}");

        char cfg_path[] = "/tmp/malphas_ai_cfg_XXXXXX";
        int cfd = mkstemp(cfg_path);
        if (cfd < 0) {
            pthread_mutex_lock(&rt->mu); ai_set_response_locked(rt, "Failed to create curl config.", MALPHAS_AI_STATE_ERROR, 500u); pthread_mutex_unlock(&rt->mu); return;
        }
        (void)fchmod(cfd, 0600);
        FILE* cf = fdopen(cfd, "wb");
        if (cf) {
            fprintf(cf, "url = \"%s\"\nheader = \"Content-Type: application/json\"\n", endpoint);
            if (is_anth) {
                fprintf(cf, "header = \"anthropic-version: 2023-06-01\"\n");
                if (api_key && api_key[0]) fprintf(cf, "header = \"x-api-key: %s\"\n", api_key);
            } else {
                if (api_key && api_key[0]) fprintf(cf, "header = \"Authorization: Bearer %s\"\n", api_key);
                if (provider_id == MALPHAS_AI_PROV_OPENROUTER) {
                    fprintf(cf, "header = \"HTTP-Referer: https://github.com/calinrus-dev/malphas\"\nheader = \"X-Title: Malphas\"\n");
                }
            }
            fclose(cf);
        } else { close(cfd); }

        char* argv[] = { "curl", "-sS", "--proto", "=http,https", "--max-time", "60", "-K", cfg_path, "--data-binary", "@-", NULL };
        rc = run_child_capture(rt, argv, body, (size_t)pos, raw_out, sizeof(raw_out));
        (void)unlink(cfg_path);
        if (rc != 0) snprintf(parsed_text, sizeof(parsed_text), "HTTP request failed (curl exit %d): %.240s", rc, raw_out);
        else {
            if (!pal_ai_json_find_str(raw_out, "content", parsed_text, (uint32_t)sizeof(parsed_text)) &&
                !pal_ai_json_find_str(raw_out, "text", parsed_text, (uint32_t)sizeof(parsed_text)) &&
                !pal_ai_json_find_str(raw_out, "message", parsed_text, (uint32_t)sizeof(parsed_text))) {
                snprintf(parsed_text, sizeof(parsed_text), "%.512s", raw_out);
            }
            if (!pal_ai_json_find_u32(raw_out, "prompt_tokens", &p_tok)) (void)pal_ai_json_find_u32(raw_out, "input_tokens", &p_tok);
            if (!pal_ai_json_find_u32(raw_out, "completion_tokens", &c_tok)) (void)pal_ai_json_find_u32(raw_out, "output_tokens", &c_tok);
        }
    }

    char tjson[AI_TOOL_JSON_MAX];
    if (pal_ai_extract_tool_json(parsed_text, tjson, (uint32_t)sizeof(tjson))) {
        char tres[AI_TOOL_JSON_MAX];
        (void)dispatch_editor_tool(rt, tjson, tres, sizeof(tres), 3000u);
        size_t cur_len = strlen(parsed_text);
        if (cur_len + 32u < sizeof(parsed_text)) {
            snprintf(parsed_text + cur_len, sizeof(parsed_text) - cur_len, "  [Tool -> %.240s]", tres);
        }
    }

    pthread_mutex_lock(&rt->mu);
    if (!rt->cancel_requested && !rt->shutdown) {
        rt->status.prompt_tokens += p_tok;
        rt->status.completion_tokens += c_tok;
        rt->status.total_tokens = rt->status.prompt_tokens + rt->status.completion_tokens;
        rt->status.est_cost_microusd += p_tok * 3u + c_tok * 15u;
        ai_set_response_locked(rt, parsed_text, (rc == 0) ? MALPHAS_AI_STATE_IDLE : MALPHAS_AI_STATE_ERROR,
                               (rc == 0) ? 0u : (uint32_t)(rc < 0 ? 500 : rc));
    }
    pthread_mutex_unlock(&rt->mu);
}

#endif /* MALPHAS_PAL_AI_HTTP_H */
