/**
 * The dsh interface URL a native client can boot without a login prompt.
 *
 * The URL carries this process's launch token, so it is a credential: hand it
 * out only over the bridge, after `hello`, and never log it.
 *
 * @module dsh-menubar/src/appurl
 */

/**
 * Ask the host for a signed-in URL of its own interface.
 *
 * dsh 0.4 moved this from `connection.authenticatedUrl` to the
 * `webserver/entry-url` event, the one the host itself prints at startup.
 *
 * @param {object} options sources.
 * @param {object} options.ctx host context.
 * @param {object} options.connection Host Connection service.
 * @param {{ warn: Function }} options.logger plugin logger.
 * @returns {string | undefined} the URL, or undefined when the host offers none.
 */
export function signedInUrl({ ctx, connection, logger }) {
  const { port, protocol } = ctx.webServer
  if (port === undefined) return undefined
  const base = `${protocol === 'https:' ? 'https' : 'http'}://127.0.0.1:${String(port)}/`
  try {
    if (typeof connection.authenticatedUrl === 'function') return connection.authenticatedUrl(base)
    const entries = []
    ctx.emit(ctx.webServer, 'webserver/entry-url', base, entries)
    return entries.find(entry => entry.open)?.url
  } catch (error) {
    // The message may quote the URL; the error's name is enough to go on.
    logger.warn(`menubar bridge: could not build a signed-in URL (${error?.name ?? 'error'})`)
    return undefined
  }
}
