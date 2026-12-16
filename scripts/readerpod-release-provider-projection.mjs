async () => {
  const account = "d8f6630c7869111a5139bc5ed4d24ace";
  const worker_name = "readerpod-edge-gateway";
  const app_name = worker_name + "-djangobackendcontainer";
  const app_id = "a03c8db2-aa89-47ab-939a-b02854a3196d";
  const prefix = "/accounts/" + account;
  const depPath = "/workers/scripts/" + worker_name + "/deployments";
  const appPath = "/containers/applications/" + app_id;
  const require = (predicate) => { if (!predicate) throw Error("exact release provider inventory unavailable"); };
  require(accountId === account);
  const get = async (path, query) => {
    const response = await cloudflare.request({method:"GET", path:prefix + path, ...(query ? {query} : {})});
    require(response.success === true);
    if (!query) require(!response.result_info?.cursor && (response.result_info?.total_pages ?? 1) <= 1);
    return response;
  };
  const [apps, app, deployments, rollouts, instances] = await Promise.all([
    get("/containers/applications"), get(appPath), get(depPath,{page:1,per_page:1}),
    get(appPath+"/rollouts"), get(appPath+"/instances-v2"),
  ]);
  const info = deployments.result_info;
  require(info?.page === 1 && info.per_page === 1 && info.count === 1 && !info.cursor &&
    Number.isInteger(info.total_pages) && info.total_pages === info.total_count && info.total_count >= 1 &&
    deployments.result?.deployments?.length === 1);
  const deployment = deployments.result.deployments[0];
  const worker = deployment.versions?.[0]?.version_id;
  require(deployment.versions?.length === 1 && deployment.versions[0].percentage === 100 &&
    /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(worker));
  const version = (await get("/workers/scripts/"+worker_name+"/versions/"+worker)).result;
  const found = apps.result.filter(row => row.name === app_name);
  require(found.length === 1 && found[0].id === app_id && app.result.id === app_id && version.id === worker);
  const listed = instances.result?.instances ?? instances.result;
  require(Array.isArray(rollouts.result) && Array.isArray(listed));
  const keep = new Set(["RELEASE_PAIR_MODE","RELEASE_VERIFY_PHASE","RELEASE_VERIFY_DJANGO_SOURCE",
    "RELEASE_EXPECTED_DJANGO_ARTIFACT","RELEASE_VERIFY_EXPIRES_AT"]);
  const readApp = app.result;
  const facts = {account, worker_name, app_id,
    applications: found.map(({id,name}) => ({id,name})),
    app: {id:readApp.id,name:readApp.name,version:readApp.version,scheduling_policy:readApp.scheduling_policy,
      active_rollout_id:readApp.active_rollout_id ?? null,configuration:{image:readApp.configuration?.image}},
    deployment: {id:deployment.id,created_on:deployment.created_on,versions:deployment.versions},
    version: {id:version.id,resources:{bindings:(version.resources?.bindings ?? []).filter(row => keep.has(row.name))
      .map(({name,type,text}) => ({name,type,...(type === "plain_text" ? {text} : {})}))}},
    rollouts: rollouts.result.filter(row => row.target_version === readApp.version).map(row => ({
      id:row.id,target_version:row.target_version,status:row.status,description:row.description,
      target_configuration:{image:row.target_configuration?.image},current_configuration:{image:row.current_configuration?.image},
    })),
    instances: {instances:listed.map(row => ({status:{state:row.status?.state},image:row.image}))},
  };
  require(JSON.stringify(facts).length < 28 * 1024);
  return {observed_at:new Date().toISOString(),facts};
}
