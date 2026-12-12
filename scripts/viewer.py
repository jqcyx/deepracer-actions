import sys
from pathlib import Path


def configure_viewer(template):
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
                const query = new URLSearchParams({topic: cam.topic, width: 160, quality: 40})
                try {
                    const response = await fetch('/' + worker + '/snapshot?' + query, {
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
    template.write_text(html, encoding='utf-8')


if __name__ == '__main__':
    configure_viewer(Path(sys.argv[1]))
