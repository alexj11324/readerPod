import {
  abs,
  em,
  Lens,
  NEU,
  PhoneMockup,
  shade,
  tint,
  type DeviceStyle,
  type PhoneMockupProps,
  type PhoneSpec,
} from "./device-mockup";

function PixelBack(variant: DeviceStyle) {
  const neu = variant === "neumorphism";
  return (
    <>
      {/* Camera bar across the back. */}
      <div
        style={{
          ...abs(-2, 96, 455, 122),
          borderRadius: em(61),
          background: neu
            ? NEU.face
            : `linear-gradient(180deg, ${tint(30)}, ${shade(12)})`,
          boxShadow: neu
            ? NEU.raised(3)
            : `0 ${em(4)} ${em(6)} rgb(0 0 0 / 0.3)`,
        }}
      />
      <div
        style={{
          ...abs(52, 116, 262, 82),
          borderRadius: em(41),
          background: neu
            ? shade(14)
            : "linear-gradient(180deg, #1a1b1f, #050506)",
        }}
      />
      <Lens x={95} y={157} d={64} neu={neu} />
      <Lens x={180} y={157} d={64} neu={neu} />
      <Lens x={265} y={157} d={54} neu={neu} />
      <div
        style={{
          ...abs(346, 146, 22, 22),
          borderRadius: "50%",
          background: neu
            ? shade(10)
            : "radial-gradient(circle, #f4efe0 0 40%, #b9b29e 70%, #6f6a5d 100%)",
        }}
      />
    </>
  );
}

export const PIXEL_SPEC: PhoneSpec = {
  label: "Pixel",
  body: { w: 451, h: 958, r: 72 },
  screen: { x: 19.5, y: 19.5, w: 412, h: 919, r: 50 },
  viewport: { w: 412, h: 919 },
  ring: 6,
  cutout: { kind: "hole", d: 24, top: 26 },
  buttons: [
    { side: "right", y: 236, h: 70 },
    { side: "right", y: 342, h: 148 },
  ],
  statusBar: 46,
  thickness: 54,
  defaultColor: "moonstone",
  back: PixelBack,
};

export type PixelMockupProps = PhoneMockupProps;

export function PixelMockup(props: PixelMockupProps) {
  return <PhoneMockup spec={PIXEL_SPEC} {...props} />;
}
