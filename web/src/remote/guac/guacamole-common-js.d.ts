// The parts of guacamole-common-js 1.6.0 that the viewer uses. The package ships no types.
declare module "guacamole-common-js" {
  interface MouseState {
    x: number;
    y: number;
    left: boolean;
    middle: boolean;
    right: boolean;
    up: boolean;
    down: boolean;
  }
  class Display {
    getElement(): HTMLElement;
    getWidth(): number;
    getHeight(): number;
    scale(scale: number): void;
    getScale(): number;
    onresize: ((width: number, height: number) => void) | null;
  }
  class Client {
    constructor(tunnel: unknown);
    connect(data?: string): void;
    disconnect(): void;
    getDisplay(): Display;
    sendKeyEvent(pressed: 0 | 1, keysym: number): void;
    sendMouseState(state: MouseState, applyDisplayScale?: boolean): void;
    sendSize(width: number, height: number): void;
    onstatechange: ((state: number) => void) | null;
    onerror: ((status: { code: number; message?: string }) => void) | null;
  }
  class Mouse {
    constructor(element: HTMLElement);
    onEach(types: string[], handler: (event: { state: MouseState }) => void): void;
  }
  class Keyboard {
    constructor(element: Element | Document);
    onkeydown: ((keysym: number) => boolean | void) | null;
    onkeyup: ((keysym: number) => void) | null;
    reset(): void;
    release?(): void;
  }
  class Parser {
    oninstruction: ((opcode: string, parameters: string[]) => void) | null;
    receive(packet: string, isBuffer?: boolean): void;
  }
  const Guacamole: { Client: typeof Client; Display: typeof Display; Mouse: typeof Mouse; Keyboard: typeof Keyboard; Parser: typeof Parser };
  export default Guacamole;
}
