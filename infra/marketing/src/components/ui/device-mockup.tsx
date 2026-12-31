import type { CSSProperties, HTMLAttributes, ReactNode } from "react";

export type DeviceStyle = "realistic" | "neumorphism";
/** `front`: flat, straight on. `tilt`: the flat front in perspective. `3d`: a solid body with depth, sides and a back. */
export type DeviceView = "front" | "tilt" | "3d";
export type DeviceOrientation = "portrait" | "landscape";

/** Named finishes. Any CSS colour also works (hex, rgb(), oklch(), var(--brand)). */
export const DEVICE_FINISHES = {
  silver: "#d6d7d9",
  "space-black": "#2c2d31",
  graphite: "#5b5d61",
  orange: "#d8743a",
  "deep-blue": "#33425e",
  porcelain: "#ece7de",
  moonstone: "#8a97a5",
  jade: "#a8c4b4",
} as const;
export type DeviceFinish = keyof typeof DEVICE_FINISHES;

export interface DeviceScreenProps {
  /** Screen content, laid out at the device's CSS viewport and scaled to fit the screen. */
  children?: ReactNode;
  /** Image (screenshot or mockup) shown on the screen. */
  src?: string;
  alt?: string;
  /** Page shown live in an iframe at the device's viewport width. */
  iframe?: string;
  /** How `src` fills the screen. Default `cover` (top-aligned). */
  fit?: "cover" | "contain";
  /** Screen background behind the content. Default black. */
  screenBackground?: string;
}

export interface DeviceMockupProps
  extends
    DeviceScreenProps,
    Omit<HTMLAttributes<HTMLDivElement>, "children" | "color" | "style"> {
  /** A named finish or any CSS colour. */
  color?: DeviceFinish | (string & {});
  /** `realistic` (lit metal and glass) or `neumorphism` (soft, clearly not real). Default `realistic`. */
  variant?: DeviceStyle;
  view?: DeviceView;
  /** 3D view only: rotation in degrees. Default { x: 8, y: -24 }. */
  rotate?: { x?: number; y?: number };
  /** Rendered width (CSS length or px). The height follows the device's true proportions. */
  width?: number | string;
  /** Glass reflection over the screen (realistic only). Default true. */
  glare?: boolean;
  /**
   * Cast shadows: the soft shadow on the floor, the drop shadow of a tilted device and the shadow
   * round a flat face. Default true. Off, neumorphism keeps only its surface bevel.
   */
  shadow?: boolean;
  style?: CSSProperties;
}

export const resolveColor = (
  color: string | undefined,
  fallback: DeviceFinish,
) =>
  (color && DEVICE_FINISHES[color as DeviceFinish]) ??
  color ??
  DEVICE_FINISHES[fallback];

/** `in oklab` mixes of the base colour (`--dm-c`): `shade(20)` is 20% black, `tint(30)` 30% white. */
export const shade = (pct: number) =>
  `color-mix(in oklab, var(--dm-c), black ${pct}%)`;
export const tint = (pct: number) =>
  `color-mix(in oklab, var(--dm-c), white ${pct}%)`;
export const em = (n: number) => `${+n.toFixed(3)}em`;

export const metalGradient = (angle: number) =>
  `linear-gradient(${angle}deg, ${tint(38)} 0%, ${shade(6)} 9%, ${tint(14)} 22%, ${shade(18)} 48%, ${tint(10)} 74%, ${shade(10)} 90%, ${tint(30)} 100%)`;

/**
 * Lightness offset of the base colour in OKLCH (`lift(0.1)` lighter, `lift(-0.1)` darker). Unlike a
 * white/black mix, the step is the same on light and dark colours, so soft shadows never glow.
 */
export const lift = (dl: number, alpha = 1) =>
  `oklch(from var(--dm-c) calc(l ${dl < 0 ? "-" : "+"} ${Math.abs(dl)}) c h / ${alpha})`;

export const NEU = {
  face: `linear-gradient(145deg, ${lift(0.035)}, ${lift(-0.025)})`,
  raised: (d: number) =>
    `${em(-d)} ${em(-d)} ${em(d * 2.4)} ${lift(0.09)}, ${em(d)} ${em(d)} ${em(d * 2.4)} ${lift(-0.16, 0.85)}`,
  /** Inner bevel only: the soft body without its cast shadows. */
  bevel: (d: number) =>
    `inset ${em(d * 0.22)} ${em(d * 0.22)} ${em(d * 0.5)} ${lift(0.07)}, inset ${em(-d * 0.22)} ${em(-d * 0.22)} ${em(d * 0.5)} ${lift(-0.06)}`,
  /** Raised and pillowed: the outer soft shadows plus an inner bevel, so the body reads as soft, not metal. */
  convex: (d: number) =>
    `${em(-d)} ${em(-d)} ${em(d * 2.4)} ${lift(0.1)}, ${em(d)} ${em(d)} ${em(d * 2.4)} ${lift(-0.18, 0.85)}, ${NEU.bevel(d)}`,
  inset: (d: number) =>
    `inset ${em(d)} ${em(d)} ${em(d * 2)} ${lift(-0.14, 0.9)}, inset ${em(-d)} ${em(-d)} ${em(d * 2)} ${lift(0.08)}`,
};

export const REAL_SHADOW = `0 ${em(2)} ${em(4)} rgb(0 0 0 / 0.16), 0 ${em(14)} ${em(30)} rgb(0 0 0 / 0.16), 0 ${em(40)} ${em(80)} rgb(0 0 0 / 0.14)`;

const abs = (x: number, y: number, w: number, h: number): CSSProperties => ({
  position: "absolute",
  left: em(x),
  top: em(y),
  width: em(w),
  height: em(h),
});
export { abs };

/** Root box: a size container whose children measure in device units (em). */
export function MockupRoot({
  units,
  aspect,
  width,
  perspective,
  label,
  color,
  style,
  children,
  ...rest
}: {
  units: number;
  aspect: number;
  width: number | string;
  perspective?: boolean;
  label: string;
  color: string;
  style?: CSSProperties;
  children: ReactNode;
} & Omit<HTMLAttributes<HTMLDivElement>, "color" | "style" | "children">) {
  return (
    <div
      role="figure"
      aria-label={label}
      data-device-mockup=""
      {...rest}
      style={{
        display: "inline-block",
        width: typeof width === "number" ? `${width}px` : width,
        maxWidth: "100%",
        containerType: "inline-size",
        verticalAlign: "top",
        ...style,
        ["--dm-c" as string]: color,
      }}
    >
      <div
        style={{
          position: "relative",
          width: "100%",
          aspectRatio: String(aspect),
          fontSize: `calc(100cqw / ${units})`,
          lineHeight: 1,
          perspective: perspective ? em(units * 3.2) : undefined,
        }}
      >
        {children}
      </div>
    </div>
  );
}

/**
 * The screen: clips content to the screen shape. Content is laid out at the device viewport
 * (`viewport` CSS px) and scaled by unit/px, so a site in the iframe renders at its real mobile or
 * laptop breakpoint. `rotated` lays a landscape viewport into a portrait screen.
 */
export function Screen({
  box,
  radius,
  viewport,
  rotated = false,
  topInset = 0,
  content,
  overlay,
  style,
}: {
  box: { x: number; y: number; w: number; h: number };
  radius: string;
  viewport: { w: number; h: number };
  rotated?: boolean;
  /** Device units reserved at the top (a status bar); content starts below it. */
  topInset?: number;
  content: DeviceScreenProps;
  overlay?: ReactNode;
  style?: CSSProperties;
}) {
  const scale = "scale(tan(atan2(1em, 1px)))";
  const [vw, vh] = rotated
    ? [viewport.h, viewport.w]
    : [viewport.w, viewport.h - topInset];
  return (
    <div
      data-dm-screen=""
      style={{
        ...abs(box.x, box.y, box.w, box.h),
        borderRadius: radius,
        overflow: "hidden",
        isolation: "isolate",
        background: content.screenBackground ?? "#000",
        ...style,
      }}
    >
      <div
        data-dm-viewport=""
        style={{
          position: "absolute",
          left: 0,
          top: em(topInset),
          width: `${vw}px`,
          height: `${vh}px`,
          transformOrigin: "0 0",
          transform: rotated
            ? `translateX(${em(box.w)}) rotate(90deg) ${scale}`
            : scale,
          overflow: "hidden",
        }}
      >
        {/* The transform above resolves em as device units; content gets normal type back. */}
        <div
          style={{
            width: "100%",
            height: "100%",
            fontSize: "16px",
            lineHeight: "normal",
          }}
        >
          <ScreenContent {...content} />
        </div>
      </div>
      {overlay}
    </div>
  );
}

function ScreenContent({
  children,
  src,
  alt = "",
  iframe,
  fit = "cover",
}: DeviceScreenProps) {
  if (children != null) return <>{children}</>;
  if (iframe) return <ScreenIframe src={iframe} />;
  if (src) return <ScreenImage src={src} alt={alt} fit={fit} />;
  return null;
}

/** A screenshot or mockup image filling the screen (top-aligned when cropped). */
export function ScreenImage({
  src,
  alt = "",
  fit = "cover",
}: {
  src: string;
  alt?: string;
  fit?: "cover" | "contain";
}) {
  return (
    <img
      src={src}
      alt={alt}
      draggable={false}
      style={{
        display: "block",
        width: "100%",
        height: "100%",
        objectFit: fit,
        objectPosition: "top center",
      }}
    />
  );
}

/** A live page at the device's viewport width. */
export function ScreenIframe({
  src,
  title = "Screen",
}: {
  src: string;
  title?: string;
}) {
  return (
    <iframe
      src={src}
      title={title}
      loading="lazy"
      style={{
        display: "block",
        width: "100%",
        height: "100%",
        border: 0,
        background: "#fff",
      }}
    />
  );
}

/** Glass reflection: one soft diagonal sheen, kept faint so content stays true. */
export const Glare = () => (
  <div
    aria-hidden
    style={{
      position: "absolute",
      inset: 0,
      pointerEvents: "none",
      background:
        "linear-gradient(118deg, rgb(255 255 255 / 0.10) 0%, rgb(255 255 255 / 0.04) 34%, rgb(255 255 255 / 0) 34.2%, rgb(255 255 255 / 0) 100%)",
      mixBlendMode: "screen",
    }}
  />
);

// ---------------------------------------------------------------------------------------------
// Phones

export interface PhoneButton {
  side: "left" | "right";
  y: number;
  h: number;
  /** Flush sapphire control (drawn darker and flatter). */
  flush?: boolean;
}

export interface PhoneSpec {
  label: string;
  body: { w: number; h: number; r: number };
  screen: { x: number; y: number; w: number; h: number; r: number };
  /** CSS viewport of the screen content. */
  viewport: { w: number; h: number };
  /** Visible metal edge from the front. */
  ring: number;
  cutout:
    | { kind: "island"; w: number; h: number; top: number }
    | { kind: "hole"; d: number; top: number };
  buttons: PhoneButton[];
  thickness: number;
  defaultColor: DeviceFinish;
  /** Back of the phone (3D view): the camera block, drawn in body units. */
  back: (variant: DeviceStyle) => ReactNode;
  /** Status bar height in screen units (portrait). */
  statusBar: number;
}

export type PhoneMockupProps = DeviceMockupProps & {
  orientation?: DeviceOrientation;
  /**
   * Draws a status bar (time, signal, wifi, battery) with `dark` or `light` text and starts the
   * content below it, for screenshots and pages that have none. Portrait only. Default off.
   */
  statusBar?: "dark" | "light";
};

const BUTTON_DEPTH = 2.6;
const SLICES = 18;

export function PhoneMockup({
  spec,
  color,
  variant = "realistic",
  view = "front",
  orientation = "portrait",
  statusBar,
  rotate,
  width = 320,
  glare = true,
  shadow = true,
  children,
  src,
  alt,
  iframe,
  fit,
  screenBackground,
  style,
  ...rest
}: PhoneMockupProps & { spec: PhoneSpec }) {
  const { body, screen } = spec;
  const pad = BUTTON_DEPTH;
  const W = body.w + pad * 2;
  const landscape = orientation === "landscape";
  const neu = variant === "neumorphism";
  const solid = view === "3d";
  const rx = rotate?.x ?? 8;
  const ry = rotate?.y ?? -24;

  // Landscape turns the portrait body about its centre, then the view rotates it in screen space.
  const VIEW_TRANSFORM: Record<DeviceView, string> = {
    front: "",
    tilt: "rotateX(12deg) rotateY(-22deg) rotateZ(2deg)",
    "3d": `rotateX(${rx}deg) rotateY(${ry}deg)`,
  };
  const viewTransform = VIEW_TRANSFORM[view];
  const transform = landscape
    ? `translate(${em(body.h / 2 - W / 2)}, ${em(W / 2 - body.h / 2)}) ${viewTransform} rotate(-90deg)`
    : viewTransform;

  const bodyRadius = em(body.r);
  const content = { children, src, alt, iframe, fit, screenBackground };
  const bar = landscape ? undefined : statusBar;

  const buttonBackground = (b: PhoneSpec["buttons"][number]) => {
    if (neu) return tint(4);
    if (b.flush) return `linear-gradient(90deg, ${shade(45)}, ${shade(30)})`;
    return `linear-gradient(${b.side === "left" ? 90 : 270}deg, ${shade(22)}, ${tint(28)} 45%, ${shade(8)})`;
  };
  const buttons = (z?: number) =>
    spec.buttons.map((b, i) => (
      <div
        key={`${z ?? "b"}-${i}`}
        aria-hidden
        style={{
          ...abs(b.side === "left" ? 0 : W - pad - 1, b.y, pad + 1, b.h),
          borderRadius: em(1.6),
          background: buttonBackground(b),
          boxShadow: neu ? NEU.raised(1.2) : undefined,
          transform: z != null ? `translateZ(${em(z)})` : undefined,
        }}
      />
    ));

  const front = (
    <div
      data-dm-body=""
      style={{
        ...abs(pad, 0, body.w, body.h),
        borderRadius: bodyRadius,
        background: neu ? NEU.face : metalGradient(100),
        boxShadow: faceShadow(neu, solid, 20, shadow),
        backfaceVisibility: solid ? "hidden" : undefined,
      }}
    >
      {neu ? (
        <div
          aria-hidden
          style={{
            ...abs(screen.x - 4, screen.y - 4, screen.w + 8, screen.h + 8),
            borderRadius: em(screen.r + 4),
            boxShadow: NEU.inset(4.5),
          }}
        />
      ) : (
        <>
          {/* Polished edge highlight, then the black glass bezel. */}
          <div
            aria-hidden
            style={{
              position: "absolute",
              inset: em(1),
              borderRadius: em(body.r - 1),
              boxShadow: `inset 0 0 0 ${em(1.2)} rgb(255 255 255 / 0.22), inset 0 0 ${em(3)} ${em(1)} rgb(0 0 0 / 0.25)`,
            }}
          />
          <div
            aria-hidden
            style={{
              position: "absolute",
              inset: em(spec.ring),
              borderRadius: em(body.r - spec.ring),
              background: "#050506",
              boxShadow: `0 0 0 ${em(0.8)} rgb(0 0 0 / 0.55)`,
            }}
          />
        </>
      )}
      <Screen
        box={screen}
        radius={em(screen.r)}
        viewport={spec.viewport}
        rotated={landscape}
        topInset={bar ? spec.statusBar : 0}
        content={{
          ...content,
          screenBackground:
            screenBackground ?? (bar === "dark" ? "#fff" : undefined),
        }}
        overlay={
          <>
            {bar && <StatusBar spec={spec} tone={bar} />}
            <Cutout cutout={spec.cutout} screenW={screen.w} neu={neu} />
            {!neu && glare && <Glare />}
          </>
        }
      />
      {!neu && (
        // Glass over the bezel: a faint top-light so the black reads as glass, not paint.
        <div
          aria-hidden
          style={{
            position: "absolute",
            inset: em(spec.ring),
            borderRadius: em(body.r - spec.ring),
            pointerEvents: "none",
            background:
              "linear-gradient(160deg, rgb(255 255 255 / 0.07), rgb(255 255 255 / 0) 30%)",
          }}
        />
      )}
    </div>
  );

  const t = spec.thickness;
  return (
    <MockupRoot
      units={landscape ? body.h : W}
      aspect={landscape ? body.h / W : W / body.h}
      width={width}
      perspective={view !== "front"}
      label={rest["aria-label"] ?? `${spec.label} mockup`}
      color={resolveColor(color, spec.defaultColor)}
      style={style}
      {...rest}
    >
      {shadow && view !== "front" && <FloorShadow neu={neu} />}
      <div
        data-dm-frame=""
        style={{
          position: "absolute",
          left: 0,
          top: 0,
          width: em(W),
          height: em(body.h),
          transform: transform || undefined,
          transformStyle: solid ? "preserve-3d" : undefined,
          filter:
            shadow && view === "tilt" && !neu
              ? `drop-shadow(${em(-18)} ${em(26)} ${em(28)} rgb(0 0 0 / 0.22))`
              : undefined,
        }}
      >
        {solid ? (
          <>
            {Array.from({ length: SLICES }, (_, i) => {
              const z = -t + (t * (i + 0.5)) / SLICES;
              // Edge light: brighter toward the middle of the band, like a rounded metal side.
              const k = Math.abs(i / (SLICES - 1) - 0.5) * 2;
              return (
                <div
                  key={i}
                  aria-hidden
                  style={{
                    ...abs(pad, 0, body.w, body.h),
                    borderRadius: bodyRadius,
                    background: neu ? tint(4 - k * 10) : metalGradient(100),
                    filter: neu
                      ? undefined
                      : `brightness(${(0.78 + (1 - k) * 0.26).toFixed(3)})`,
                    transform: `translateZ(${em(z)})`,
                  }}
                />
              );
            })}
            {[-t * 0.3, -t * 0.5, -t * 0.7].map((z) => buttons(z))}
            <div
              aria-hidden
              data-dm-back=""
              style={{
                ...abs(pad, 0, body.w, body.h),
                borderRadius: bodyRadius,
                background: neu
                  ? NEU.face
                  : `linear-gradient(200deg, ${tint(16)}, ${shade(10)})`,
                transform: `translateZ(${em(-t)}) rotateY(180deg)`,
                backfaceVisibility: "hidden",
                overflow: "hidden",
              }}
            >
              {spec.back(variant)}
            </div>
            <div
              style={{
                position: "absolute",
                inset: 0,
                transform: "translateZ(0.01em)",
                transformStyle: "preserve-3d",
              }}
            >
              {front}
            </div>
          </>
        ) : (
          <>
            {buttons()}
            {front}
          </>
        )}
      </div>
    </MockupRoot>
  );
}

/** Time on the left; signal, wifi and battery on the right; split around the cutout. */
function StatusBar({
  spec,
  tone,
}: {
  spec: PhoneSpec;
  tone: "dark" | "light";
}) {
  const c = tone === "dark" ? "#000" : "#fff";
  const { screen, cutout } = spec;
  const island = cutout.kind === "island";
  const side = island ? (screen.w - cutout.w) / 2 : screen.w / 2;
  const h = spec.statusBar;
  const zone = (
    justify: CSSProperties["justifyContent"],
    pad: CSSProperties,
  ): CSSProperties => ({
    position: "absolute",
    top: 0,
    height: em(h),
    width: em(side),
    display: "flex",
    alignItems: "center",
    justifyContent: justify,
    ...pad,
  });
  return (
    <div
      aria-hidden
      data-dm-statusbar=""
      style={{
        position: "absolute",
        inset: `0 0 auto 0`,
        height: em(h),
        color: c,
        zIndex: 1,
      }}
    >
      <div
        style={zone(island ? "center" : "flex-start", {
          left: em(island ? 10 : 24),
        })}
      >
        <span
          style={{
            fontFamily:
              'ui-sans-serif, system-ui, -apple-system, "Segoe UI", sans-serif',
            fontWeight: 600,
            fontSize: em(island ? 17 : 14),
            letterSpacing: "-0.01em",
          }}
        >
          9:41
        </span>
      </div>
      <div
        style={{
          ...zone(island ? "center" : "flex-end", {
            right: em(island ? 10 : 24),
          }),
          gap: em(6),
        }}
      >
        <svg width={em(18)} height={em(12)} viewBox="0 0 18 12" fill={c}>
          <rect x="0" y="8" width="3" height="4" rx="1" />
          <rect x="5" y="5.5" width="3" height="6.5" rx="1" />
          <rect x="10" y="3" width="3" height="9" rx="1" />
          <rect x="15" y="0" width="3" height="12" rx="1" />
        </svg>
        <svg width={em(16)} height={em(12)} viewBox="0 0 16 12" fill={c}>
          <path d="M8 2.2c2.4 0 4.6.9 6.3 2.5l1.2-1.3A10.6 10.6 0 0 0 8 .4 10.6 10.6 0 0 0 .5 3.4l1.2 1.3A8.9 8.9 0 0 1 8 2.2Zm0 3.6c1.4 0 2.7.5 3.7 1.4L13 5.9A7.3 7.3 0 0 0 8 4a7.3 7.3 0 0 0-5 1.9l1.3 1.3c1-.9 2.3-1.4 3.7-1.4Zm0 3.4c.5 0 1 .2 1.3.5L8 11.6 6.7 9.7c.3-.3.8-.5 1.3-.5Z" />
        </svg>
        <svg width={em(26)} height={em(12)} viewBox="0 0 26 12">
          <rect
            x="0.5"
            y="0.5"
            width="22"
            height="11"
            rx="3.5"
            fill="none"
            stroke={c}
            strokeOpacity="0.4"
          />
          <rect x="2" y="2" width="19" height="8" rx="2" fill={c} />
          <path
            d="M24 4v4c.8-.3 1.4-1.1 1.4-2s-.6-1.7-1.4-2Z"
            fill={c}
            fillOpacity="0.4"
          />
        </svg>
      </div>
    </div>
  );
}

function Cutout({
  cutout,
  screenW,
  neu,
}: {
  cutout: PhoneSpec["cutout"];
  screenW: number;
  neu: boolean;
}) {
  const fill = neu ? shade(62) : "#000";
  if (cutout.kind === "island") {
    return (
      <div
        aria-hidden
        data-dm-cutout=""
        style={{
          ...abs((screenW - cutout.w) / 2, cutout.top, cutout.w, cutout.h),
          borderRadius: em(cutout.h / 2),
          background: fill,
          zIndex: 1,
        }}
      >
        {!neu && (
          // Front camera lens, barely visible as on the real glass.
          <div
            style={{
              ...abs(cutout.w - cutout.h * 0.5 - 12, cutout.h / 2 - 6, 12, 12),
              borderRadius: "50%",
              background:
                "radial-gradient(circle at 35% 35%, #2a3550 0, #0b0f1a 45%, #000 70%)",
            }}
          />
        )}
      </div>
    );
  }
  return (
    <div
      aria-hidden
      data-dm-cutout=""
      style={{
        ...abs(
          screenW / 2 - cutout.d / 2,
          cutout.top - cutout.d / 2,
          cutout.d,
          cutout.d,
        ),
        borderRadius: "50%",
        background: neu
          ? fill
          : "radial-gradient(circle at 38% 36%, #232c40 0, #07090f 42%, #000 62%)",
        boxShadow: neu ? undefined : `0 0 0 ${em(0.6)} rgb(255 255 255 / 0.06)`,
        zIndex: 1,
      }}
    />
  );
}

/** Soft contact shadow under tilted and 3D views. */
export function FloorShadow({ neu }: { neu: boolean }) {
  return (
    <div
      aria-hidden
      data-dm-shadow=""
      style={{
        position: "absolute",
        left: "12%",
        right: "6%",
        bottom: "-3%",
        height: "8%",
        borderRadius: "50%",
        background: neu
          ? `radial-gradient(closest-side, ${shade(30)}, transparent)`
          : "radial-gradient(closest-side, rgb(0 0 0 / 0.28), transparent)",
        filter: `blur(${em(10)})`,
      }}
    />
  );
}

/** A camera lens: dark glass, ring and a small reflection. */
export function Lens({
  x,
  y,
  d,
  neu,
}: {
  x: number;
  y: number;
  d: number;
  neu?: boolean;
}) {
  return (
    <div
      style={{
        ...abs(x - d / 2, y - d / 2, d, d),
        borderRadius: "50%",
        background: neu
          ? `radial-gradient(circle at 50% 50%, ${shade(55)} 0 38%, ${tint(6)} 40% 100%)`
          : `radial-gradient(circle at 50% 50%, #0a0d16 0 26%, #1b2234 30%, #05060a 46%, #3a3b40 49%, #1c1d21 56%, ${shade(30)} 60%, ${tint(22)} 72%, ${shade(25)} 100%)`,
        boxShadow: neu
          ? NEU.raised(1.6)
          : `0 ${em(1.5)} ${em(3)} rgb(0 0 0 / 0.35)`,
      }}
    >
      {!neu && (
        <div
          style={{
            position: "absolute",
            left: "34%",
            top: "30%",
            width: "14%",
            height: "14%",
            borderRadius: "50%",
            background: "rgb(180 200 255 / 0.45)",
            filter: `blur(${em(0.6)})`,
          }}
        />
      )}
    </div>
  );
}

/** Drop shadow of a flat front face; a solid 3D body draws its own sides instead. */
export function faceShadow(
  neu: boolean,
  solid: boolean,
  depth: number,
  shadow = true,
) {
  if (solid) return undefined;
  if (!shadow) return neu ? NEU.bevel(depth) : undefined;
  return neu ? NEU.convex(depth) : REAL_SHADOW;
}
