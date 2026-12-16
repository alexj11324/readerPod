// Explicit signed actor for pure synthetic feature tests. The actual Worker
// auth gate still runs. Tests of denial must call their ordinary worker.
export function verifiedProductFixture(worker, registerVerifier, {
  actor = "readerpod-product-fixture-owner", token = "readerpod-synthetic-product-token",
} = {}) {
  return async function signed(request, env, ctx) {
    const headers = new Headers(request.headers);
    if (!headers.has("Authorization")) headers.set("Authorization", "Bearer " + token);
    registerVerifier(async value => value === token
      ? {ok:true,sub:actor}
      : {ok:false,reason:"invalid"});
    try { return await worker.fetch(new Request(request.clone(),{headers}), env, ctx); }
    finally { registerVerifier(null); }
  };
}

// Use inside an existing container-hook assertion; non-setup requests still
// reach the original feature fixture unmodified.
export async function linkedReceiptForSyntheticActor(req,{
  actor="readerpod-product-fixture-owner",secret="synthetic-linked-fixture",artifact="d".repeat(64),
}={}){
  if (new URL(req.url).pathname!=="/v1/internal/users/session/initialize-v1") return null;
  if(req.method!=="POST" || req.headers.get("X-ReaderPod-Api-User-Id")!==actor ||
      req.headers.get("X-Worker-Secret")!==secret ||
      req.headers.get("X-ReaderPod-Expected-Django-Artifact")!==artifact ||
      (await req.text())!=="{}") throw Error("Invalid synthetic linked-owner request");
  return Response.json({policy:"readerpod-account-v1",ready:true},{
    headers:{"Cache-Control":"private, no-store","X-ReaderPod-Django-Artifact":artifact},
  });
}

// For lower-level feature tests explicitly exercising an already-linked actor.
// This uses the existing test-only namespace transport, not a Worker auth
// override. Real/negative authority tests must not use this synthetic profile.
export function verifiedLinkedProductFixture(worker, registerVerifier, options={}) {
  const actor=options.actor ?? "readerpod-product-fixture-owner";
  const signed=verifiedProductFixture(worker,registerVerifier,options);
  return (request,env,ctx) => {
    const artifact=env.RELEASE_EXPECTED_DJANGO_ARTIFACT ?? "d".repeat(64);
    const secret=env.WORKER_SHARED_SECRET ?? env.INTERNAL_WORKER_SECRET ?? "synthetic-linked-fixture";
    const upstream=env.DJANGO_BACKEND?.__fetch?.bind(env.DJANGO_BACKEND);
    const backend={...env.DJANGO_BACKEND,async __fetch(req){
      return await linkedReceiptForSyntheticActor(req,{actor,secret,artifact}) ??
        upstream?.(req) ?? Response.json({code:"CONTAINER_STUB"},{status:503});
    }};
    return signed(request,{
      ...env,DJANGO_BACKEND:backend,WORKER_SHARED_SECRET:secret,
      RELEASE_PAIR_MODE:env.RELEASE_PAIR_MODE ?? "artifact-v1",RELEASE_EXPECTED_DJANGO_ARTIFACT:artifact,
    },ctx);
  };
}
