import {spawnSync} from 'node:child_process';
for(const [cmd,args] of [['npm',['run','lint']],['npm',['run','check']],['npm',['run','build']]]){
 const r=spawnSync(cmd,args,{stdio:'inherit'});
 if(r.status!==0)process.exit(r.status??1);
}
