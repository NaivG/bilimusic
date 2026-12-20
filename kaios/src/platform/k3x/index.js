/**
 * KaiOS 3.x / 4.0 (Gecko 84+) platform adapter entry.
 * Exports every runtime value declared in ../index.d.ts.
 */

import { openUrl, openActivity, configureDevice } from './activity.js'
import { audioChannel } from './audio.js'
import {
  settings,
  contacts,
  power,
  alarms,
  deviceStorage,
  deviceCapabilities,
} from './system.js'
import { notifications } from './notifications.js'
import { systemMessages } from './messages.js'
import { http } from './http.js'
import { appStorage } from './storage.js'

export const platformTarget = 'k3x'
export const platformName = 'KaiOS 3.x / 4.0 (Gecko 84+)'

export {
  openUrl,
  openActivity,
  configureDevice,
  audioChannel,
  settings,
  contacts,
  power,
  alarms,
  deviceStorage,
  deviceCapabilities,
  notifications,
  systemMessages,
  http,
  appStorage,
}

export default {
  platformTarget,
  platformName,
  openUrl,
  openActivity,
  configureDevice,
  audioChannel,
  settings,
  contacts,
  power,
  alarms,
  deviceStorage,
  deviceCapabilities,
  notifications,
  systemMessages,
  http,
  appStorage,
}
