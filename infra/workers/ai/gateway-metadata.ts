export type EdgeVertexAIGatewayTrigger =
  | "user_tap_translate"
  | "user_tap_folio"
  | "user_tap_summary"
  | "user_request_entity_resolve";

export type EdgeAIGatewayTrigger =
  | EdgeVertexAIGatewayTrigger
  | "user_tap_tts"
  | "system_library_backfill"
  | "system_discover_jev"
  | "operator_public_recovery"
  | "system_public_recovery"
  | "system_author_enrichment"
  | "system_publisher_brand_enrichment";

export function edgeAIGatewayMetadataFields(
  action: string,
  trigger: EdgeAIGatewayTrigger,
  extra: Record<string, string> = {}
): Record<string, string> {
  return {
    action,
    trigger,
    surface: "edge_worker",
    ...extra,
  };
}

export function edgeAIGatewayMetadata(
  action: string,
  trigger: EdgeAIGatewayTrigger,
  extra: Record<string, string> = {}
): string {
  return JSON.stringify(edgeAIGatewayMetadataFields(action, trigger, extra));
}
