// Run in the signed-in Open WebUI browser console; session cookies stay in-browser.
(async () => {
    const privateIPv4 = /^(10\.\d+\.\d+\.\d+|192\.168\.\d+\.\d+|172\.(1[6-9]|2\d|3[01])\.\d+\.\d+)$/;
    if (location.origin !== "http://127.0.0.1:3000" &&
        !(location.protocol === "https:" && privateIPv4.test(location.hostname))) {
        throw new Error("Run this check on the server's signed-in localhost or private-LAN HTTPS WebUI page.");
    }
    const headers = { "Content-Type": "application/json" };
    const modelsResponse = await fetch("/api/models", {
        headers,
        credentials: "same-origin",
    });
    if (!modelsResponse.ok) {
        throw new Error(`WebUI models HTTP ${modelsResponse.status}`);
    }
    const models = await modelsResponse.json();
    const modelId = ["qwen4-35b-a3b", "qwen2.5-vl-3b"].find(
        id => models.data.some(model => model.id === id)
    );
    if (!modelId) {
        throw new Error("The configured model is not listed in WebUI.");
    }
    if (models.data.some(model => model.id === "local-vision")) {
        throw new Error("The retired duplicate model alias is still listed.");
    }
    const chat = async messages => {
        const response = await fetch("/api/chat/completions", {
            method: "POST",
            headers,
            credentials: "same-origin",
            body: JSON.stringify({
                model: modelId,
                messages,
                max_tokens: 80,
                temperature: 0,
                reasoning_effort: "none",
                stream: false,
            }),
        });
        if (!response.ok) {
            throw new Error(`WebUI chat HTTP ${response.status}: ${await response.text()}`);
        }
        const result = await response.json();
        return result.choices[0].message.content;
    };
    const text = await chat([{ role: "user", content: "Reply with the word READY." }]);
    if (!text.toUpperCase().includes("READY")) {
        throw new Error(`Unexpected text response: ${text}`);
    }
    const canvas = document.createElement("canvas");
    canvas.width = 224;
    canvas.height = 224;
    const context = canvas.getContext("2d");
    context.fillStyle = "#ff0000";
    context.fillRect(0, 0, 224, 224);
    const redImage = canvas.toDataURL("image/png");
    const vision = await chat([{ role: "user", content: [
        { type: "image_url", image_url: { url: canvas.toDataURL("image/png") } },
        { type: "text", text: "What is the dominant color? Answer with one color word." },
    ] }]);
    if (!vision.toLowerCase().includes("red")) {
        throw new Error(`Unexpected image response: ${vision}`);
    }
    let twoImages = null;
    let retainedImages = null;
    if (modelId === "qwen4-35b-a3b") {
        context.fillStyle = "#0000ff";
        context.fillRect(0, 0, 224, 224);
        const history = [{
            role: "user",
            content: [
                { type: "text", text: "Name the two solid colors in image order. Answer with two color words." },
                { type: "image_url", image_url: { url: redImage } },
                { type: "image_url", image_url: { url: canvas.toDataURL("image/png") } },
            ],
        }];
        twoImages = await chat(history);
        if (!/red[\s\S]*blue/i.test(twoImages)) {
            throw new Error(`Unexpected two-image response: ${twoImages}`);
        }
        history.push({ role: "assistant", content: twoImages });
        history.push({ role: "user", content: "Repeat those two colors in their original order." });
        retainedImages = await chat(history);
        if (!/red[\s\S]*blue/i.test(retainedImages)) {
            throw new Error(`Unexpected retained-image history response: ${retainedImages}`);
        }
    }
    const receipt = {
        passed: true,
        route: "authenticated Open WebUI -> vLLM",
        model: modelId,
        text,
        vision,
        two_images: twoImages,
        retained_two_image_history: retainedImages,
        two_image_history_checked: modelId === "qwen4-35b-a3b",
        native_machine_tool_execution_verified: false,
        checked_at: new Date().toISOString(),
    };
    console.log(JSON.stringify(receipt));
    return receipt;
})();
