// Run on the signed-in local WebUI page. Session cookies and API keys stay private.
(async () => {
    if (location.origin !== "http://127.0.0.1:3000") {
        throw new Error("Run on the local Open WebUI page.");
    }
    const get = async path => {
        const response = await fetch(path, { credentials: "same-origin" });
        if (!response.ok) throw new Error(`Machine route HTTP ${response.status}: ${path}`);
        return response;
    };
    const machineResponse = await get("/api/v1/machines/");
    if (!machineResponse.headers.get("content-type")?.includes("application/json")) {
        throw new Error("Machine API returned a page instead of JSON.");
    }
    const machines = await machineResponse.json();
    if (!machines.some(machine => machine.id === "cad-workspace")) {
        throw new Error("Private CAD machine is unavailable to this signed-in user.");
    }
    const shellResponse = await fetch("/api/v1/machines/cad-workspace/execute?wait=10", {
        method: "POST",
        credentials: "same-origin",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ command: "printf WEBUI_SHELL_READY", cwd: "/workspace/cad" }),
    });
    if (!shellResponse.ok) throw new Error(`WebUI shell HTTP ${shellResponse.status}`);
    const shell = await shellResponse.json();
    if (shell.exit_code !== 0 ||
        !shell.output.map(item => item.data).join("").includes("WEBUI_SHELL_READY")) {
        throw new Error("Authenticated WebUI shell round trip failed.");
    }
    const root = "/api/v1/machines/cad-workspace/files/serve/workspace/cad/environment-smoke/";
    const html = await (await get(root + "index.html")).text();
    if (!html.includes("CAD environment smoke") || !html.includes("<svg")) {
        throw new Error("Authenticated HTML preview content mismatch.");
    }
    const png = new Uint8Array(await (await get(root + "preview.png")).arrayBuffer());
    if (png[0] !== 137 || png[1] !== 80 || png[2] !== 78 || png[3] !== 71) {
        throw new Error("Authenticated PNG preview content mismatch.");
    }
    const receipt = await (await get(root + "terminal-receipt.json")).json();
    if (!receipt.terminal_shell || !receipt.managed_browser_http_render) {
        throw new Error("Execution and browser evidence is incomplete.");
    }
    const result = {
        passed: true,
        scope: receipt.scope,
        cad_geometry_verified: receipt.cad_geometry_verified === true ||
            receipt.watertight_stl_roundtrip === true,
        webui_authenticated_preview: true,
        webui_authenticated_shell: true,
        machine: "cad-workspace",
        checked_at: new Date().toISOString(),
    };
    console.log(JSON.stringify(result));
    return result;
})();
