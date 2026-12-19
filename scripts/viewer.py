import sys
from pathlib import Path


def configure_viewer(template, show_training_graph=False):
    html = template.read_text(encoding='utf-8')
    html = html.replace("'kvs_stream'", "'main_camera'")
    html = html.replace('var cameras = [', 'const candidateCameras = [', 1)
    setup = '        let { robo, camera, quality, width }'
    html = html.replace(setup, '''        const cameras = candidateCameras.filter(cam => cam.id === 'main_camera')

''' + setup, 1)

    start = html.index('        cameras.forEach(camera => {')
    end = html.index("        cameraSelect.addEventListener('change'", start)
    html = html[:start] + '''        function addCameraOption(cam) {
            const option = document.createElement('option')
            option.value = cam.id
            option.textContent = cam.id
            cameraSelect.appendChild(option)
        }

        cameras.forEach(addCameraOption)
        const preferredCamera = camera
        if (camera !== 'all' && !cameras.some(cam => cam.id === camera)) {
            camera = 'main_camera'
            window.history.replaceState({}, '', createUrl(robo, camera, quality, width).href)
        }

        async function discoverCameras(attempt) {
            const worker = robomakerContainers.includes(robo) ? robo : robomakerContainers[0]
            if (!worker) return
            const pending = candidateCameras.filter(cam => !cameras.includes(cam))
            await Promise.all(pending.map(async cam => {
                // SimApp's web_video_server expects literal slashes in the topic, as /stream does.
                const snapshotUrl = '/' + worker + '/snapshot?topic=' + cam.topic + '&width=160&quality=40'
                try {
                    const response = await fetch(snapshotUrl, {
                        cache: 'no-store', signal: AbortSignal.timeout(3500),
                    })
                    if (response.ok && response.headers.get('Content-Type')?.startsWith('image/')) {
                        const frame = await createImageBitmap(await response.blob())
                        frame.close()
                        cameras.push(cam)
                        addCameraOption(cam)
                        if (cam.id === preferredCamera && cameraSelect.value === 'main_camera') {
                            cameraSelect.value = cam.id
                            updatePage()
                        }
                    }
                } catch {
                    // A camera can begin publishing after the simulator starts driving.
                }
            }))
            if (cameras.length < candidateCameras.length && attempt < 5) {
                setTimeout(() => discoverCameras(attempt + 1), 10000)
            }
        }

        discoverCameras(1)
''' + html[end:]
    html = html.replace('location.href = url.href',
                        "window.history.replaceState({}, '', url.href)\n                buildElements()")
    html = html.replace('<head>', '<head>\n    <meta name="viewport" content="width=device-width, initial-scale=1">', 1)
    html = html.replace('roboMaker.appendChild(roboMakerTitle)',
                        'if (robomakerContainers.length > 1) roboMaker.appendChild(roboMakerTitle)', 1)
    html = html.replace('image.style.width = validatedWidth', 'frame.style.width = validatedWidth', 1)
    html = html.replace('const image = document.createElement(\'img\')', '''const frame = document.createElement('div')
                                frame.className = 'camera-frame'
                                if (camera.id === 'main_camera') frame.classList.add('camera-frame--follow')
                                const image = document.createElement('img')''', 1)
    html = html.replace('div.appendChild(image)', 'frame.appendChild(image)\n                                div.appendChild(frame)', 1)
    html = html.replace('widthSelectionValue = urlWidthSelection || widthSelectionValue', '''widthSelectionValue = urlWidthSelection || widthSelectionValue
            const numericWidth = Number(widthSelectionValue)
            const validatedWidth = Math.min(1920, Math.max(160, isNaN(numericWidth) ? 160 : numericWidth))
            mainContainer.parentElement.style.setProperty('--camera-width', validatedWidth + 'px')''', 1)
    html = html.replace('''                                const numericWidth = Number(widthSelectionValue)
                                const validatedWidth = Math.min(1920, Math.max(160, isNaN(numericWidth) ? 160 : numericWidth))

''', '', 1)
    html = html.replace('</style>', '''
        .container { position: static; }
        .navbar { position: static; flex-wrap: wrap; align-items: center; gap: 8px 24px;
                  padding: 12px clamp(12px, 3vw, 32px); }
        h1.navbar-header { padding: 0; overflow-wrap: anywhere; }
        .select-options { flex-wrap: wrap; gap: 8px 16px; }
        .select { margin: 0; }
        .select input { width: 64px; }
        .viewer-content { width: min(calc(100% - 32px), 1080px); margin: 24px auto 40px;
                          display: grid; gap: 24px; }
        #main-container { min-width: 0; padding: 0; }
        .robo-maker { min-width: 0; max-width: 100%; box-sizing: border-box;
                      border: 1px solid #384455; padding: 12px; margin: 0; }
        .robo-camera-group { justify-content: center; gap: 12px; }
        .card { max-width: 100%; margin: 0; box-shadow: none; }
        .card h3 { margin: 0 0 8px; font-size: 1rem; }
        .camera-frame { max-width: 100%; overflow: hidden; border-radius: 8px; }
        .camera-frame .card-img { display: block; width: 100%; height: auto; }
        /* The 4:3 follow feed has a top band about 16% of its height. */
        .camera-frame--follow .card-img { margin-top: -12%; }
        .viewer-content iframe { display: block; width: min(calc(100% - 26px), var(--camera-width, 480px));
                                 height: 320px; margin-inline: auto; border: 0; border-radius: 10px;
                                 background: #161e2d; }
    </style>''', 1)
    graph = ''
    if show_training_graph:
        graph = '\n            <iframe src="/training-graph/" title="实时训练奖励趋势"></iframe>'
    camera_container = '        <div id="main-container">\n        </div>'
    html = html.replace(camera_container, f'''        <div class="viewer-content">
            <div id="main-container"></div>{graph}
        </div>''', 1)
    template.write_text(html, encoding='utf-8')


if __name__ == '__main__':
    configure_viewer(Path(sys.argv[1]), show_training_graph=sys.argv[2:] == ['train'])
