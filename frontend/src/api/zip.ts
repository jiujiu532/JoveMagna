// 保存选择器必须在用户点击的调用栈中打开，不能等服务器完成打包后再请求。
type SavePicker = (options: {
  suggestedName: string
  types: { description: string; accept: Record<string, string[]> }[]
}) => Promise<FileSystemFileHandle>

export function chooseZip(name: string) {
  const picker = (window as Window & { showSaveFilePicker?: SavePicker }).showSaveFilePicker
  if (!window.isSecureContext || !picker) return
  return picker.call(window, {
    suggestedName: name,
    types: [{ description: 'ZIP 压缩包', accept: { 'application/zip': ['.zip'] } }],
  })
}

// 对整个归档（包括目录和原图）做流式 CRC32，查验传输错误；身份与传输安全仍由 HTTPS 提供。
const crcTable = Uint32Array.from({ length: 256 }, (_, value) => {
  for (let bit = 0; bit < 8; bit++) value = (value >>> 1) ^ (value & 1 ? 0xedb88320 : 0)
  return value
})

function verifyReceipt(expected: string, actual: number, length: number, received: number, tail: Uint8Array) {
  if (expected !== ((~actual) >>> 0).toString(16).padStart(8, '0') ||
      received !== length || tail.length !== 22 || tail[0] !== 0x50 || tail[1] !== 0x4b ||
      tail[2] !== 5 || tail[3] !== 6 || !(tail[10] || tail[11]) || tail[20] || tail[21]) {
    throw new Error('ZIP 接收不完整，未交付文件，请重试')
  }
}

export async function receiveZip(
  res: Response,
  file: FileSystemFileHandle | undefined,
  name: string,
  signal: AbortSignal,
  onReceive: () => void,
) {
  signal.throwIfAborted()
  if (!res.ok) {
    const body = await res.json().catch(() => null)
    throw new Error(typeof body?.error === 'string' ? body.error : `ZIP 生成失败（${res.status}）`)
  }
  const length = Number(res.headers.get('Content-Length'))
  const expected = res.headers.get('X-Archive-CRC32') ?? ''
  if (res.status !== 200 || !res.body || res.headers.get('Content-Type')?.split(';')[0] !== 'application/zip' ||
      !Number.isSafeInteger(length) || length <= 22 || !/^[0-9a-f]{8}$/.test(expected)) {
    await res.body?.cancel().catch(() => {})
    throw new Error('未收到有效的 ZIP 文件，请重试')
  }
  onReceive()
  let received = 0
  let crc = -1
  const tail = new Uint8Array(22)
  const checked = res.body.pipeThrough(new TransformStream<Uint8Array, Uint8Array>({
    transform(chunk, controller) {
      received += chunk.length
      if (received > length) throw new Error('ZIP 大小不符，请重试')
      for (let i = 0; i < chunk.length; i++) crc = (crc >>> 8) ^ crcTable[(crc ^ chunk[i]) & 255]
      const last = chunk.subarray(-tail.length)
      tail.copyWithin(0, last.length)
      tail.set(last, tail.length - last.length)
      controller.enqueue(chunk)
    },
    flush() {
      signal.throwIfAborted()
      verifyReceipt(expected, crc, length, received, tail)
    },
  }), { signal })
  if (file) {
    // 流中断或校验不符时 pipeTo 自动 abort，只有验证通过后才关闭提交。
    const writer = await file.createWritable().catch(async (error) => {
      await checked.cancel().catch(() => {})
      throw error
    })
    await checked.pipeTo(writer, { signal })
    return 'written'
  }

  // 不支持流式文件句柄时交给浏览器下载，不声称用户已保存。
  const blob = await new Response(checked).blob()
  signal.throwIfAborted()
  const a = document.createElement('a')
  a.href = URL.createObjectURL(blob)
  a.download = name
  document.body.appendChild(a)
  a.click()
  a.remove()
  setTimeout(() => URL.revokeObjectURL(a.href), 60_000)
  return 'handed-off'
}
