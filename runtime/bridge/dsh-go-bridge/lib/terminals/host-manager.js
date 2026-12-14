// Host terminal manager entry. The behavior tests precede its implementation.
export function createHostTerminalManager() {
  return {
    async create() { throw new Error('Host terminal creation is not implemented'); },
    list() { return []; },
    attach() { throw new Error('Host terminal attachment is not implemented'); },
    retain() { throw new Error('Host terminal retention is not implemented'); },
    async close() {},
    async dispose() {},
  };
}
