import Metal

/// Makes a texture's GPU writes visible to the CPU's `MTLTexture.getBytes` on a Mac whose GPU has its own memory.
///
/// On Apple silicon the CPU and GPU share memory, so once the command buffer has completed, `getBytes` sees what the
/// GPU wrote. On an Intel Mac's discrete GPU the texture has to be synchronized first: without this, the pixels read
/// back are the ones from before the GPU's work, and a Smudge or Liquify stroke (see `MetalWarp.read`) or a dispersed
/// filter's result (see `MetalDispersion.run`) comes back untouched.
func synchronizeForCPURead(_ texture: MTLTexture, device: MTLDevice, queue: MTLCommandQueue) {
    guard !device.hasUnifiedMemory,
          let buffer = queue.makeCommandBuffer(),
          let blit = buffer.makeBlitCommandEncoder() else { return }
    blit.synchronize(resource: texture)
    blit.endEncoding()
    buffer.commit()
    buffer.waitUntilCompleted()
}
