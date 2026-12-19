// Optional standalone plugin only for the owner's authenticated private Main
// Web profile. Do not install it as a Presales patch. Deny unbound installs.
import {dirname} from 'node:path'
import {fileURLToPath} from 'node:url'
import {inject, register} from './host.mjs'
export {inject}
export function apply(ctx,config) {
  if (!config?.owner || !config?.privateWorkspaceID) throw Error('Private Main workspace and owner are required')
  register(ctx,{scope:'main',owner:config.owner,privateWorkspaceID:config.privateWorkspaceID,
    home:dirname(dirname(fileURLToPath(import.meta.url)))})
}
