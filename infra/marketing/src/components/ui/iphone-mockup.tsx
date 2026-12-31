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

function IPhoneBack(variant: DeviceStyle) {
  const neu = variant === "neumorphism";
  return (
    <>
      {/* Full-width camera plateau. */}
      <div
        style={{
          ...abs(0, 0, 434, 262),
          borderRadius: `${em(70)} ${em(70)} ${em(22)} ${em(22)}`,
          background: neu
            ? NEU.face
            : `linear-gradient(180deg, ${tint(20)}, ${shade(4)})`,
          boxShadow: neu
            ? NEU.raised(3)
            : `0 ${em(3)} ${em(5)} rgb(0 0 0 / 0.28)`,
        }}
      />
      <Lens x={92} y={82} d={92} neu={neu} />
      <Lens x={92} y={186} d={92} neu={neu} />
      <Lens x={182} y={134} d={92} neu={neu} />
      <div
        style={{
          ...abs(330, 62, 26, 26),
          borderRadius: "50%",
          background: neu
            ? shade(10)
            : "radial-gradient(circle, #f4efe0 0 40%, #b9b29e 70%, #6f6a5d 100%)",
        }}
      />
      <div
        style={{
          ...abs(330, 168, 26, 26),
          borderRadius: "50%",
          background: neu
            ? shade(16)
            : "radial-gradient(circle, #15161a 0 50%, #2c2d33 100%)",
        }}
      />
    </>
  );
}

export const IPHONE_SPEC: PhoneSpec = {
  label: "iPhone",
  body: { w: 434, h: 906, r: 78 },
  screen: { x: 16, y: 16, w: 402, h: 874, r: 62 },
  viewport: { w: 402, h: 874 },
  ring: 5,
  cutout: { kind: "island", w: 125, h: 37, top: 11 },
  buttons: [
    { side: "left", y: 196, h: 48 },
    { side: "left", y: 282, h: 86 },
    { side: "left", y: 392, h: 86 },
    { side: "right", y: 302, h: 136 },
    { side: "right", y: 586, h: 94, flush: true },
  ],
  statusBar: 58,
  thickness: 53,
  defaultColor: "silver",
  back: IPhoneBack,
};

export type IPhoneMockupProps = PhoneMockupProps;

export function IPhoneMockup(props: IPhoneMockupProps) {
  return <PhoneMockup spec={IPHONE_SPEC} {...props} />;
}
