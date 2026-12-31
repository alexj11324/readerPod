import { describe, expect, test } from "bun:test";

import {
  formatPageTitle,
  resolveSiteDescription,
  resolveSiteName,
} from "./site-identity";

describe("formatPageTitle", () => {
  test("adds the site name to a page title", () => {
    expect(formatPageTitle("Pricing", "Acme")).toBe("Pricing | Acme");
  });

  test("shows the site name alone when the page is the site", () => {
    expect(formatPageTitle("Acme", "Acme")).toBe("Acme");
  });

  test("never shows the starter's placeholder name", () => {
    expect(
      formatPageTitle(
        "Waymo - Self-Driving Cars - Autonomous Vehicles - Ride-Hail",
        "Ploy Astro Starter",
      ),
    ).toBe("Waymo - Self-Driving Cars - Autonomous Vehicles - Ride-Hail");
    expect(formatPageTitle("Pricing", "Starter")).toBe("Pricing");
  });

  test("leaves no dangling separator when the site name is empty", () => {
    expect(
      formatPageTitle(
        "OperGo — Quote, source & track custom parts in one place",
        "",
      ),
    ).toBe("OperGo — Quote, source & track custom parts in one place");
    expect(formatPageTitle("Pricing", "   ")).toBe("Pricing");
  });

  test("trims stray separators from the page title", () => {
    expect(
      formatPageTitle("Create Online Invitations | CreatEcards |", ""),
    ).toBe("Create Online Invitations | CreatEcards");
    expect(formatPageTitle(" — Pricing - ", "Acme")).toBe("Pricing | Acme");
  });

  test("does not repeat a site name the page title already has", () => {
    expect(
      formatPageTitle("Amboro | Built by the team behind FX Replay", "Amboro"),
    ).toBe("Amboro | Built by the team behind FX Replay");
    expect(
      formatPageTitle(
        "Create Online Invitations with Canva & Collect RSVPs (FREE) | CreatEcards",
        "CreatEcards",
      ),
    ).toBe(
      "Create Online Invitations with Canva & Collect RSVPs (FREE) | CreatEcards",
    );
    expect(
      formatPageTitle("spacesheep — Spaces of the future", "spacesheep"),
    ).toBe("spacesheep — Spaces of the future");
  });

  test("matches the site name as a whole word only", () => {
    expect(formatPageTitle("Google Ads guide", "Go")).toBe(
      "Google Ads guide | Go",
    );
  });

  test("falls back to the site name when the page title is empty", () => {
    expect(formatPageTitle("", "Acme")).toBe("Acme");
    expect(formatPageTitle(" | ", "Acme")).toBe("Acme");
  });
});

describe("resolveSiteName", () => {
  test("keeps a real site name", () => {
    expect(resolveSiteName(" Acme ")).toBe("Acme");
  });

  test("drops empty and placeholder names", () => {
    expect(resolveSiteName(undefined)).toBeUndefined();
    expect(resolveSiteName("")).toBeUndefined();
    expect(resolveSiteName("Ploy Astro Starter")).toBeUndefined();
  });
});

describe("resolveSiteDescription", () => {
  test("keeps a real description", () => {
    expect(resolveSiteDescription(" Rides with no driver. ")).toBe(
      "Rides with no driver.",
    );
  });

  test("drops empty and placeholder descriptions", () => {
    expect(resolveSiteDescription(undefined)).toBeUndefined();
    expect(resolveSiteDescription("  ")).toBeUndefined();
    expect(
      resolveSiteDescription(
        "A production-ready Astro starter for marketing sites, built to deploy on Ploy.",
      ),
    ).toBeUndefined();
  });
});
