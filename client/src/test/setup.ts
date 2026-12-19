import { cleanup } from "@testing-library/react";
import { afterEach, beforeAll } from "vitest";
import { resetResources } from "../services/resource";

beforeAll(() => {
  // jsdom implements <dialog> only partly: emulate showModal/close with the `open` attribute.
  const proto = HTMLDialogElement.prototype as HTMLDialogElement & { showModal?: () => void };
  if (typeof proto.showModal !== "function") {
    proto.showModal = function showModal(this: HTMLDialogElement) { this.setAttribute("open", ""); };
  }
  if (typeof proto.close !== "function") {
    proto.close = function close(this: HTMLDialogElement) { this.removeAttribute("open"); };
  }
  if (typeof window.matchMedia !== "function") {
    window.matchMedia = ((query: string) => ({
      matches: false, media: query, onchange: null,
      addEventListener: () => undefined, removeEventListener: () => undefined,
      addListener: () => undefined, removeListener: () => undefined, dispatchEvent: () => false,
    })) as typeof window.matchMedia;
  }
});

afterEach(() => {
  cleanup();
  resetResources();
  localStorage.clear();
});
