const ORIGINAL = Symbol.for('cordis.original');
const ISOLATE = Symbol.for('cordis.isolate');
const raw = value => value?.[ORIGINAL] ?? value;

function decorate(target, name, wrap) {
  const descriptor = Object.getOwnPropertyDescriptor(target, name);
  const replacement = wrap(target[name]);
  Object.defineProperty(target, name, {
    configurable: descriptor?.configurable ?? true,
    enumerable: descriptor?.enumerable ?? false,
    writable: descriptor?.writable ?? true,
    value: replacement,
  });
  return () => {
    if (Object.getOwnPropertyDescriptor(target, name)?.value !== replacement) return;
    if (descriptor) Object.defineProperty(target, name, descriptor);
    else delete target[name];
  };
}

// One physical allocation pool spans all execution providers in this bridge.
// A shell's top-level exit is not managed process quiescence: only successful
// terminate returns its permit. Controller retained screens have a later lifetime.
export function createTerminalAdmission(readLimit) {
  const providers = new Map();
  let occupied = 0;
  function install(value) {
    const runtime = raw(value);
    if (!runtime || typeof runtime.spawnTerminal !== 'function' || providers.has(runtime)) return;
    const restore = decorate(runtime, 'spawnTerminal', original => async function (...args) {
      const limit = readLimit();
      if (limit !== undefined && occupied >= limit) {
        // Public Typert cross-bundle marker, also used by agent watch errors.
        throw Object.assign(new Error('Host terminal limit reached'), {
          code: 'terminal/limit-reached', isDSHRemoteError: true, details: {limit},
        });
      }
      occupied++;
      let held = true;
      const release = () => { if (held) { held = false; occupied--; } };
      let handle;
      try { handle = await Reflect.apply(original, this, args); }
      catch (error) { release(); throw error; }
      try {
        // Decorate the handle itself: providers retain it and can call terminate
        // during disposal or natural-exit cleanup without using our return view.
        const restoreHandle = decorate(raw(handle), 'terminate', terminate => async function (...params) {
          const result = await Reflect.apply(terminate, this, params);
          release();
          restoreHandle();
          return result;
        });
      } catch (error) {
        // An incompatible handle must not escape as an untracked allocation.
        // If cleanup fails its permit stays occupied, just like failed terminate.
        await handle.terminate();
        release();
        throw error;
      }
      return handle;
    });
    providers.set(runtime, restore);
  }
  return {
    install,
    dispose() {
      for (const restore of providers.values()) restore();
      providers.clear();
      // Live handles keep their cleanup hook until their original owner closes
      // them. The gate never terminates them; provider dependency teardown can.
    },
  };
}

export function mountTerminalAdmission(ctx) {
  let closed = false;
  const configuration = () => {
    if (closed) return;
    const label = ctx[ISOLATE]?.terminalController;
    const provision = label === undefined ? undefined : ctx.reflect?.store[label];
    const fiber = provision?.ctx.fiber;
    if (provision?.name !== 'terminalController' || provision.value === undefined || fiber?.state !== 2) return;
    // Public scope/provision metadata identifies the actual provider. Its
    // effective config is published before activation, but survives unload.
    const policy = fiber.effectiveConfig;
    if (Number.isSafeInteger(policy?.maxTerminals) && policy.maxTerminals >= 1) return policy;
  };
  // Other controller consumers can run before an inject callback in this
  // bridge. Read the current, active provider synchronously on every reserve.
  const admission = createTerminalAdmission(() => configuration()?.maxTerminals);
  Object.defineProperty(admission, 'configuration', {get: configuration});
  const stop = ctx.on('internal/service', (name, value) => {
    if (name === 'subprocess') admission.install(value);
  }, {global: true, prepend: true});
  const store = ctx.reflect?.store;
  if (store) for (const key of Reflect.ownKeys(store)) {
    if (store[key].name === 'subprocess') admission.install(store[key].value);
  }
  ctx.effect(() => () => { closed = true; stop?.(); admission.dispose(); }, 'dsh-go-bridge: terminal admission');
  // Scanning existing providers covers future calls only. This mount does not
  // advertise Host terminal support or assert that earlier pending spawns are known.
  // Mandatory provider injection can only become ready after the hook is installed.
  ctx.provide('dshGoTerminalAdmission', admission);
  return admission;
}
