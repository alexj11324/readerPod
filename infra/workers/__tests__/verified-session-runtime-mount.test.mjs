import assert from "node:assert/strict";
import {test} from "node:test";
import {buildContainerForwardRequest,DjangoBackendContainer} from "../index.ts";

test("reviewed session source and preference command switch are never derived from ordinary config",()=>{
  const env={CLERK_ISSUER:"https://active.fixture.invalid",CLERK_JWKS_URL:"https://active.fixture.invalid/.well-known/jwks.json"};
  const unknown = new DjangoBackendContainer({},env).envVars;
  assert.equal(unknown.READERPOD_CLERK_SOURCE_ISSUER,undefined);
  assert.equal(unknown.READERPOD_DISCOVER_PREFERENCE_COMMANDS_ENABLED,undefined);
  const config={...env,READERPOD_CLERK_SOURCE_ISSUER:"https://original.fixture.invalid",
    CLERK_AUTHORIZED_PARTIES:"https://native.fixture.invalid",CLERK_AUDIENCE:"readerpod-fixture",
    READERPOD_DISCOVER_PREFERENCE_COMMANDS_ENABLED:"true"};
  const declared = new DjangoBackendContainer({},config).envVars;
  assert.equal(declared.CLERK_ISSUER,env.CLERK_ISSUER);
  assert.equal(declared.READERPOD_CLERK_SOURCE_ISSUER,config.READERPOD_CLERK_SOURCE_ISSUER);
  assert.equal(declared.CLERK_AUTHORIZED_PARTIES,config.CLERK_AUTHORIZED_PARTIES);
  assert.equal(declared.CLERK_AUDIENCE,config.CLERK_AUDIENCE);
  assert.equal(declared.READERPOD_DISCOVER_PREFERENCE_COMMANDS_ENABLED,"true");
  const noMagic = new DjangoBackendContainer({}, {...env,READERPOD_DISCOVER_PREFERENCE_COMMANDS_ENABLED:"yes"}).envVars;
  assert.equal(noMagic.READERPOD_DISCOVER_PREFERENCE_COMMANDS_ENABLED,undefined);
});

test("forwarded owner and worker authority cannot survive through alias spellings", ()=>{
  const request=new Request("https://fixture.invalid/v1/library/items",{headers:{
    "X-Worker-Secret":"spoof-one","X_Worker_Secret":"spoof-two",
    "X-ReaderPod-Api-User-Id":"spoof-owner-a","X_ReaderPod_Api_User_Id":"spoof-owner-b",
    "Authorization":"Bearer ordinary-account-fixture",
  }});
  const ordinary=buildContainerForwardRequest(request);
  for(const key of ["X-Worker-Secret","X_Worker_Secret","X-ReaderPod-Api-User-Id","X_ReaderPod_Api_User_Id"]){
    assert.equal(ordinary.headers.get(key),null);
  }
  assert.equal(ordinary.headers.get("Authorization"),"Bearer ordinary-account-fixture");
  const trusted=buildContainerForwardRequest(request,{workerSecret:"scoped-fixture-secret",verifiedApiUserId:"actual-owner"});
  assert.equal(trusted.headers.get("X-Worker-Secret"),"scoped-fixture-secret");
  assert.equal(trusted.headers.get("X-ReaderPod-Api-User-Id"),"actual-owner");
  assert.equal(trusted.headers.get("X_Worker_Secret"),null);
  assert.equal(trusted.headers.get("X_ReaderPod_Api_User_Id"),null);
});
