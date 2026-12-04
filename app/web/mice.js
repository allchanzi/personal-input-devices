// Schematic top views of Logitech mice with clickable buttons (drawn here, not product images).
// Each hotspot carries data-btn="<control name>" as reported by personalinputd.

const BODY = 'fill="#181825" stroke="#45475a" stroke-width="2"';

const MODELS = {
  // MX Master 3S: thumb rest with gesture button, thumb wheel and back/forward on the left side.
  master: {
    match: /mx master/i,
    viewBox: "0 0 260 360",
    body: `<path ${BODY} d="M120 18c-46 2-74 30-78 84l-4 60c-24 6-30 28-26 58l8 50c6 40 42 74 104 76 70 2 106-34 110-104l6-116C244 54 200 16 120 18z"/>
           <path fill="none" stroke="#45475a" stroke-width="2" d="M132 20v118M44 150c40-12 120-14 196-6"/>`,
    buttons: {
      left: `<path d="M120 20c-44 2-70 30-74 80l-3 44c26-8 56-10 87-10V20z"/>`,
      right: `<path d="M134 20c64 2 102 34 104 86l-2 34c-30-4-66-6-102-6V20z"/>`,
      middle: `<rect x="124" y="46" width="18" height="52" rx="9"/>`,
      wheel_mode: `<rect x="126" y="106" width="14" height="16" rx="4"/>`,
      thumb_wheel_up: `<path d="M14 186l40-6v12l-40 6z"/>`,
      thumb_wheel_down: `<path d="M16 202l40-6v12l-40 6z"/>`,
      forward: `<rect x="20" y="222" width="34" height="14" rx="5"/>`,
      back: `<rect x="24" y="242" width="34" height="14" rx="5"/>`,
      gesture: `<path d="M22 268c8 30 26 46 56 52l6-24c-18-6-30-16-36-34z"/>`,
    },
    labels: {
      left: [70, 70], right: [200, 70], middle: [175, 40, 142, 70], wheel_mode: [180, 128, 140, 114],
      thumb_wheel_up: [-60, 176, 14, 188], thumb_wheel_down: [-60, 206, 16, 204], forward: [-60, 230, 20, 229],
      back: [-60, 254, 24, 249], gesture: [-60, 300, 30, 290],
    },
  },
  // ERGO M575S: trackball under the thumb, back/forward beside the left button.
  trackball: {
    match: /m575|ergo/i,
    viewBox: "0 0 260 360",
    body: `<path ${BODY} d="M130 20c-62 0-100 40-104 110l-6 90c-4 74 40 120 110 122 74 2 116-46 114-120l-4-96C236 60 196 20 130 20z"/>
           <circle cx="78" cy="208" r="44" fill="#435275" stroke="#89b4fa" stroke-width="3"/>
           <circle cx="66" cy="194" r="12" fill="#cdd6f422"/>`,
    buttons: {
      left: `<path d="M130 22c-56 0-92 36-98 96l-2 30c32-8 66-12 92-12V22z"/>`,
      right: `<path d="M140 22c56 2 92 38 96 98l2 28c-30-8-64-12-98-12V22z"/>`,
      middle: `<rect x="122" y="54" width="22" height="50" rx="11"/>`,
      back: `<rect x="40" y="128" width="30" height="12" rx="5"/>`,
      forward: `<rect x="40" y="112" width="30" height="12" rx="5"/>`,
    },
    labels: {
      left: [80, 70], right: [195, 70], middle: [190, 40, 144, 70], forward: [-50, 110, 40, 118], back: [-50, 140, 40, 134],
    },
  },
  // Lift: vertical mouse seen from the thumb side.
  lift: {
    match: /lift/i,
    viewBox: "0 0 260 360",
    body: `<path ${BODY} d="M150 24c-60 6-92 52-98 120l-8 92c-4 60 30 98 96 100 66 2 100-34 98-96l-6-116C228 64 204 18 150 24z"/>`,
    buttons: {
      left: `<path d="M150 26c-54 6-84 46-90 104l-2 18c30-6 62-8 92-8z"/>`,
      right: `<path d="M160 26c44 0 64 40 68 90l2 26c-22-2-46-2-70-2z"/>`,
      middle: `<rect x="146" y="56" width="18" height="44" rx="9"/>`,
      wheel_mode: `<rect x="148" y="108" width="14" height="14" rx="4"/>`,
      forward: `<rect x="46" y="190" width="34" height="14" rx="5"/>`,
      back: `<rect x="48" y="212" width="34" height="14" rx="5"/>`,
    },
    labels: {
      left: [90, 80], right: [200, 80], middle: [200, 44, 164, 74], wheel_mode: [205, 130, 162, 116],
      forward: [-40, 196, 46, 197], back: [-40, 222, 48, 219],
    },
  },
  // Anything else: a plain mouse.
  generic: {
    match: /./,
    viewBox: "0 0 260 360",
    body: `<path ${BODY} d="M130 20c-60 0-96 40-98 110l-2 110c0 64 40 100 100 100s100-36 100-100l-2-110C226 60 190 20 130 20z"/>`,
    buttons: {
      left: `<path d="M126 22c-54 2-88 36-92 100l-1 30h93z"/>`,
      right: `<path d="M134 22c54 2 88 36 92 100l1 30h-93z"/>`,
      middle: `<rect x="120" y="50" width="20" height="50" rx="10"/>`,
      forward: `<rect x="22" y="170" width="14" height="30" rx="5"/>`,
      back: `<rect x="22" y="206" width="14" height="30" rx="5"/>`,
    },
    labels: { left: [80, 70], right: [190, 70], middle: [190, 40, 140, 70], forward: [-40, 180, 22, 185], back: [-40, 230, 22, 221] },
  },
};

export const BUTTON_NAMES = {
  left: "Left click", right: "Right click", middle: "Middle click", back: "Back", forward: "Forward",
  gesture: "Gesture (thumb)", wheel_mode: "Wheel mode", thumb_wheel_up: "Thumb wheel ↑", thumb_wheel_down: "Thumb wheel ↓",
};

export function modelFor(name) { return Object.values(MODELS).find((m) => m.match.test(name)); }

/**
 * SVG of the device. `state(name)` → "selected" | "mapped" | "fixed" | "" for each button;
 * buttons the device does not report are not drawn.
 */
export function mouseSvg(name, available, state) {
  const m = modelFor(name);
  const parts = [m.body];
  const labels = [];
  for (const [btn, shape] of Object.entries(m.buttons)) {
    if (!available.includes(btn)) continue;
    const st = state(btn);
    parts.push(`<g class="hs ${st}" data-btn="${btn}">${shape}<title>${BUTTON_NAMES[btn] ?? btn}</title></g>`);
    const l = m.labels[btn];
    if (l) {
      const [x, y, lx, ly] = l;
      if (lx !== undefined) labels.push(`<line x1="${x < 0 ? x + 58 : x - 4}" y1="${y - 4}" x2="${lx}" y2="${ly}" class="lead"/>`);
      labels.push(`<text x="${x}" y="${y}" class="lbl ${st}" data-btn="${btn}" text-anchor="${x < 0 ? "start" : "middle"}">${(BUTTON_NAMES[btn] ?? btn).replace(" click", "")}</text>`);
    }
  }
  const [, , w, hgt] = m.viewBox.split(" ").map(Number);
  return `<svg class="mouse" viewBox="-70 0 ${w + 70} ${hgt}" xmlns="http://www.w3.org/2000/svg">${parts.join("")}${labels.join("")}</svg>`;
}
