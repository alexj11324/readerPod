import type { CSSProperties, ReactNode } from "react";
import {
  abs,
  em,
  faceShadow,
  FloorShadow,
  Glare,
  metalGradient,
  MockupRoot,
  NEU,
  resolveColor,
  Screen,
  shade,
  tint,
  type DeviceMockupProps,
} from "./device-mockup";

export const MACBOOK_SPEC = {
  label: "MacBook",
  lid: { w: 1563, h: 1062, rTop: 36, rBottom: 14 },
  screen: { x: 25.5, y: 20, w: 1512, h: 982, r: 18 },
  viewport: { w: 1512, h: 982 },
  notch: { w: 186, h: 32, r: 10 },
  ring: 4,
  /** Front view: the base's front lip, wider than the lid as seen from slightly above. */
  lip: { w: 1640, h: 44 },
  base: { d: 1105, t: 55 },
  lidThickness: 22,
  defaultColor: "space-black" as const,
};

export type MacBookMockupProps = DeviceMockupProps & {
  /** 3D view: how far the lid leans back from upright, in degrees. Default 14. */
  lidAngle?: number;
};

const S = MACBOOK_SPEC;
const W = S.lip.w;
const H = S.lid.h + S.lip.h;
const LID_X = (W - S.lid.w) / 2;

export function MacBookMockup({
  color,
  variant = "realistic",
  view = "front",
  rotate,
  lidAngle = 14,
  width = 640,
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
}: MacBookMockupProps) {
  const neu = variant === "neumorphism";
  const solid = view === "3d";
  const content = { children, src, alt, iframe, fit, screenBackground };
  const lidRadius = `${em(S.lid.rTop)} ${em(S.lid.rTop)} ${em(S.lid.rBottom)} ${em(S.lid.rBottom)}`;

  const lidFace = (
    <div
      data-dm-body=""
      style={{
        ...abs(0, 0, S.lid.w, S.lid.h),
        borderRadius: lidRadius,
        background: neu ? NEU.face : metalGradient(100),
        boxShadow: faceShadow(neu, solid, 30, shadow),
        backfaceVisibility: solid ? "hidden" : undefined,
      }}
    >
      {neu ? (
        <div
          aria-hidden
          style={{
            ...abs(
              S.screen.x - 6,
              S.screen.y - 6,
              S.screen.w + 12,
              S.screen.h + 12,
            ),
            borderRadius: em(S.screen.r + 6),
            boxShadow: NEU.inset(7),
          }}
        />
      ) : (
        <div
          aria-hidden
          style={{
            position: "absolute",
            inset: em(S.ring),
            borderRadius: `${em(S.lid.rTop - S.ring)} ${em(S.lid.rTop - S.ring)} ${em(S.lid.rBottom - 2)} ${em(S.lid.rBottom - 2)}`,
            background: "#060607",
            boxShadow: `0 0 0 ${em(1)} rgb(0 0 0 / 0.5)`,
          }}
        />
      )}
      <Screen
        box={S.screen}
        radius={`${em(S.screen.r)} ${em(S.screen.r)} 0 0`}
        viewport={S.viewport}
        content={content}
        overlay={
          <>
            <div
              aria-hidden
              data-dm-cutout=""
              style={{
                ...abs((S.screen.w - S.notch.w) / 2, 0, S.notch.w, S.notch.h),
                borderRadius: `0 0 ${em(S.notch.r)} ${em(S.notch.r)}`,
                background: neu ? shade(62) : "#060607",
                zIndex: 1,
              }}
            >
              {!neu && (
                <div
                  style={{
                    ...abs(S.notch.w / 2 - 5, 11, 10, 10),
                    borderRadius: "50%",
                    background:
                      "radial-gradient(circle at 35% 35%, #26304a, #05070c 70%)",
                  }}
                />
              )}
            </div>
            {!neu && glare && <Glare />}
          </>
        }
      />
    </div>
  );

  if (!solid) {
    return (
      <MockupRoot
        units={W}
        aspect={W / H}
        width={width}
        perspective={view === "tilt"}
        label={rest["aria-label"] ?? `${S.label} mockup`}
        color={resolveColor(color, S.defaultColor)}
        style={style}
        {...rest}
      >
        {shadow && view === "tilt" && <FloorShadow neu={neu} />}
        <div
          data-dm-frame=""
          style={{
            position: "absolute",
            inset: 0,
            transform:
              view === "tilt"
                ? "rotateX(10deg) rotateY(-20deg) scale(0.9)"
                : undefined,
            filter:
              shadow && view === "tilt" && !neu
                ? `drop-shadow(${em(-40)} ${em(50)} ${em(60)} rgb(0 0 0 / 0.2))`
                : undefined,
          }}
        >
          <div style={{ ...abs(LID_X, 0, S.lid.w, S.lid.h) }}>{lidFace}</div>
          <Lip neu={neu} shadow={shadow} />
        </div>
      </MockupRoot>
    );
  }

  const rx = rotate?.x ?? -18;
  const ry = rotate?.y ?? -26;
  const t = S.lidThickness;
  return (
    <MockupRoot
      units={W}
      aspect={W / (H * 1.3)}
      width={width}
      perspective
      label={rest["aria-label"] ?? `${S.label} mockup`}
      color={resolveColor(color, S.defaultColor)}
      style={style}
      {...rest}
    >
      {shadow && <FloorShadow neu={neu} />}
      <div
        data-dm-frame=""
        style={{
          position: "absolute",
          left: 0,
          top: em(-H * 0.04),
          width: em(W),
          height: em(H),
          transformStyle: "preserve-3d",
          transformOrigin: `50% ${em(S.lid.h)} ${em(S.base.d / 2)}`,
          transform: `scale(0.64) rotateX(${rx}deg) rotateY(${ry}deg)`,
        }}
      >
        {/* Lid: front face, aluminium edge and back, hinged at the bottom. */}
        <div
          style={{
            ...abs(LID_X, 0, S.lid.w, S.lid.h),
            transformStyle: "preserve-3d",
            transformOrigin: "50% 100%",
            transform: `rotateX(${lidAngle}deg)`,
          }}
        >
          {Array.from({ length: 5 }, (_, i) => (
            <div
              key={i}
              aria-hidden
              style={{
                ...abs(0, 0, S.lid.w, S.lid.h),
                borderRadius: lidRadius,
                background: neu ? tint(2) : metalGradient(100),
                filter: neu ? undefined : "brightness(0.86)",
                transform: `translateZ(${em(-t + (t * (i + 0.5)) / 5)})`,
              }}
            />
          ))}
          <div
            aria-hidden
            style={{
              ...abs(0, 0, S.lid.w, S.lid.h),
              borderRadius: lidRadius,
              background: neu
                ? NEU.face
                : `linear-gradient(200deg, ${tint(18)}, ${shade(10)})`,
              transform: `translateZ(${em(-t)}) rotateY(180deg)`,
              backfaceVisibility: "hidden",
            }}
          />
          <div
            style={{
              position: "absolute",
              inset: 0,
              transform: "translateZ(0.01em)",
            }}
          >
            {lidFace}
          </div>
        </div>
        {/* Base: lies flat from the hinge toward the viewer. */}
        <div
          style={{
            ...abs(LID_X, S.lid.h, S.lid.w, S.base.d),
            transformStyle: "preserve-3d",
            transformOrigin: "50% 0",
            transform: "rotateX(90deg)",
          }}
        >
          {Array.from({ length: 8 }, (_, i) => (
            <div
              key={i}
              aria-hidden
              style={{
                ...abs(0, 0, S.lid.w, S.base.d),
                borderRadius: em(40),
                background: neu
                  ? tint(2)
                  : `linear-gradient(90deg, ${shade(18)}, ${tint(16)} 50%, ${shade(18)})`,
                filter: neu
                  ? undefined
                  : `brightness(${(0.7 + (i / 7) * 0.2).toFixed(3)})`,
                transform: `translateZ(${em(-S.base.t + (S.base.t * (i + 0.5)) / 8)})`,
              }}
            />
          ))}
          <Deck neu={neu} />
        </div>
      </div>
    </MockupRoot>
  );
}

function Lip({ neu, shadow }: { neu: boolean; shadow: boolean }) {
  const notchW = 260;
  const cast = neu
    ? NEU.raised(18)
    : `0 ${em(14)} ${em(28)} rgb(0 0 0 / 0.22), 0 ${em(3)} ${em(5)} rgb(0 0 0 / 0.2)`;
  return (
    <div
      aria-hidden
      style={{
        ...abs(0, S.lid.h - 2, W, S.lip.h + 2),
        borderRadius: `${em(4)} ${em(4)} ${em(30)} ${em(30)} / ${em(4)} ${em(4)} ${em(22)} ${em(22)}`,
        background: neu
          ? NEU.face
          : `linear-gradient(180deg, ${tint(46)} 0%, ${tint(12)} 12%, ${shade(4)} 45%, ${shade(30)} 100%)`,
        boxShadow: shadow ? cast : undefined,
      }}
    >
      {/* Thumb scoop for opening the lid. */}
      <div
        style={{
          ...abs((W - notchW) / 2, 0, notchW, 10),
          borderRadius: `0 0 ${em(60)} ${em(60)} / 0 0 ${em(10)} ${em(10)}`,
          background: neu
            ? shade(4)
            : `linear-gradient(180deg, ${shade(30)}, ${shade(6)})`,
          boxShadow: neu
            ? NEU.inset(1.6)
            : `inset 0 ${em(2)} ${em(4)} rgb(0 0 0 / 0.35)`,
        }}
      />
    </div>
  );
}

/** Top of the base: speaker grilles, keyboard and trackpad, in base units (y = 0 at the hinge). */
function Deck({ neu }: { neu: boolean }) {
  const keyBg = neu ? tint(6) : "linear-gradient(180deg, #1d1e21, #0e0f11)";
  const key = (w: number, h: number, i: number): ReactNode => (
    <div
      key={i}
      style={{
        flex: `${w} 1 0`,
        height: em(h),
        borderRadius: em(9),
        background: keyBg,
        boxShadow: neu
          ? NEU.raised(1.6)
          : `inset 0 ${em(1.5)} 0 rgb(255 255 255 / 0.06), 0 ${em(1)} ${em(1.5)} rgb(0 0 0 / 0.5)`,
      }}
    />
  );
  const rows: [number[], number][] = [
    [[1.5, ...Array(12).fill(1), 1], 54],
    [[...Array(13).fill(1), 1.5], 92],
    [[1.5, ...Array(12).fill(1), 1], 92],
    [[1.8, ...Array(11).fill(1), 1.8], 92],
    [[2.3, ...Array(10).fill(1), 2.3], 92],
  ];
  const grille: CSSProperties = {
    borderRadius: em(10),
    background: `radial-gradient(circle, ${neu ? shade(22) : shade(52)} 0 ${em(1.8)}, transparent ${em(2.2)}) 0 0 / ${em(9)} ${em(9)}`,
    opacity: 0.9,
  };
  return (
    <div
      style={{
        position: "absolute",
        inset: 0,
        borderRadius: em(40),
        background: neu
          ? NEU.face
          : `linear-gradient(180deg, ${tint(14)}, ${shade(2)} 70%, ${shade(6)})`,
        boxShadow: neu
          ? undefined
          : `inset 0 ${em(2)} 0 rgb(255 255 255 / 0.18)`,
      }}
    >
      <div style={{ ...abs(28, 54, 72, 596), ...grille }} />
      <div style={{ ...abs(1463, 54, 72, 596), ...grille }} />
      <div
        style={{
          ...abs(120, 46, 1323, 612),
          borderRadius: em(18),
          background: neu ? shade(3) : shade(42),
          boxShadow: neu
            ? NEU.inset(2.5)
            : `inset 0 ${em(3)} ${em(6)} rgb(0 0 0 / 0.35)`,
          padding: em(14),
          display: "flex",
          flexDirection: "column",
          gap: em(12),
        }}
      >
        {rows.map(([keys, h], r) => (
          <div key={r} style={{ display: "flex", gap: em(12) }}>
            {keys.map((w, i) => key(w, h, i))}
          </div>
        ))}
        <div style={{ display: "flex", gap: em(12), alignItems: "flex-end" }}>
          {[1, 1, 1.2, 1.4, 5.6, 1.4, 1.2].map((w, i) => key(w, 92, i))}
          <div
            style={{
              flex: "3.2 1 0",
              display: "flex",
              gap: em(10),
              alignItems: "flex-end",
            }}
          >
            {key(1, 42, 0)}
            <div
              style={{
                flex: "1 1 0",
                display: "flex",
                flexDirection: "column",
                gap: em(6),
              }}
            >
              {key(1, 42, 1)}
              {key(1, 42, 2)}
            </div>
            {key(1, 42, 3)}
          </div>
        </div>
      </div>
      <div
        style={{
          ...abs((S.lid.w - 690) / 2, 686, 690, 392),
          borderRadius: em(22),
          background: neu
            ? NEU.face
            : `linear-gradient(180deg, ${tint(10)}, ${shade(4)})`,
          boxShadow: neu
            ? NEU.inset(2)
            : `inset 0 0 0 ${em(1.5)} ${shade(14)}, inset 0 ${em(2)} ${em(3)} rgb(255 255 255 / 0.12)`,
        }}
      />
    </div>
  );
}
