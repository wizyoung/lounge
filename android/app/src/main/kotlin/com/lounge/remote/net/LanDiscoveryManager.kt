package com.lounge.remote.net

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import com.lounge.remote.data.DiscoveredMac
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.net.Inet4Address
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/**
 * Zero-config mDNS (`_livingroom._tcp.`) discovery using Android NsdManager.
 * Uses a process-wide daemon executor so Android 14+ asynchronous `onServiceInfoCallbackUnregistered`
 * callbacks never throw `RejectedExecutionException` during ViewModel/Activity teardown.
 */
class LanDiscoveryManager(context: Context) {
  private val appContext = context.applicationContext
  private val nsdManager = appContext.getSystemService(Context.NSD_SERVICE) as? NsdManager
  private val wifiManager = appContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager

  private val discoveredMap = ConcurrentHashMap<String, DiscoveredMac>()
  private val _discovered = MutableStateFlow<List<DiscoveredMac>>(emptyList())
  val discovered: StateFlow<List<DiscoveredMac>> = _discovered.asStateFlow()

  private val _scanning = MutableStateFlow(false)
  val scanning: StateFlow<Boolean> = _scanning.asStateFlow()

  private var multicastLock: WifiManager.MulticastLock? = null
  private var discoveryListener: NsdManager.DiscoveryListener? = null
  private val activeServiceCallbacks = mutableListOf<Any>()

  fun startDiscovery() {
    val mgr = nsdManager ?: return
    stopDiscovery()
    discoveredMap.clear()
    _discovered.value = emptyList()

    runCatching {
      val lock = wifiManager?.createMulticastLock("lounge-mdns")?.apply {
        setReferenceCounted(false)
        acquire()
      }
      multicastLock = lock
    }

    val listener = object : NsdManager.DiscoveryListener {
      override fun onStartDiscoveryFailed(serviceType: String?, errorCode: Int) {
        _scanning.value = false
        stopDiscovery()
      }

      override fun onStopDiscoveryFailed(serviceType: String?, errorCode: Int) {
        _scanning.value = false
      }

      override fun onDiscoveryStarted(serviceType: String?) {
        _scanning.value = true
      }

      override fun onDiscoveryStopped(serviceType: String?) {
        _scanning.value = false
      }

      override fun onServiceFound(serviceInfo: NsdServiceInfo) {
        if (!serviceInfo.serviceType.contains("_livingroom._tcp")) return
        resolveService(mgr, serviceInfo)
      }

      override fun onServiceLost(serviceInfo: NsdServiceInfo) {
        discoveredMap.remove(serviceInfo.serviceName)
        publishSorted()
      }
    }

    discoveryListener = listener
    runCatching {
      mgr.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
    }.onFailure {
      _scanning.value = false
      releaseMulticastLock()
    }
  }

  private fun resolveService(mgr: NsdManager, info: NsdServiceInfo) {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      val callback = object : NsdManager.ServiceInfoCallback {
        override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) = Unit

        override fun onServiceUpdated(serviceInfo: NsdServiceInfo) {
          val ipv4 = serviceInfo.hostAddresses.firstOrNull { it is Inet4Address }?.hostAddress
            ?: serviceInfo.hostAddresses.firstOrNull()?.hostAddress
            ?: return
          val host = if (ipv4.contains(':')) "[$ipv4]" else ipv4
          val port = serviceInfo.port.takeIf { it in 1..65535 } ?: 47831
          discoveredMap[serviceInfo.serviceName] = DiscoveredMac(
            serviceName = serviceInfo.serviceName,
            host = host,
            port = port,
          )
          publishSorted()
        }

        override fun onServiceLost() {
          discoveredMap.remove(info.serviceName)
          publishSorted()
        }

        override fun onServiceInfoCallbackUnregistered() = Unit
      }
      synchronized(activeServiceCallbacks) {
        activeServiceCallbacks.add(callback)
      }
      runCatching {
        mgr.registerServiceInfoCallback(info, sharedNsdExecutor, callback)
      }
    } else {
      @Suppress("DEPRECATION")
      mgr.resolveService(
        info,
        object : NsdManager.ResolveListener {
          override fun onResolveFailed(serviceInfo: NsdServiceInfo?, errorCode: Int) = Unit
          override fun onServiceResolved(serviceInfo: NsdServiceInfo) {
            @Suppress("DEPRECATION")
            val rawHost = serviceInfo.host?.hostAddress ?: return
            val host = if (rawHost.contains(':')) "[$rawHost]" else rawHost
            val port = serviceInfo.port.takeIf { it in 1..65535 } ?: 47831
            discoveredMap[serviceInfo.serviceName] = DiscoveredMac(
              serviceName = serviceInfo.serviceName,
              host = host,
              port = port,
            )
            publishSorted()
          }
        },
      )
    }
  }

  private fun publishSorted() {
    _discovered.value = discoveredMap.values.sortedBy { it.serviceName.lowercase() }
  }

  fun stopDiscovery() {
    val mgr = nsdManager
    val listener = discoveryListener
    discoveryListener = null
    if (mgr != null && listener != null) {
      runCatching { mgr.stopServiceDiscovery(listener) }
    }
    if (mgr != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      val callbacks = synchronized(activeServiceCallbacks) {
        val copy = activeServiceCallbacks.toList()
        activeServiceCallbacks.clear()
        copy
      }
      for (cb in callbacks) {
        if (cb is NsdManager.ServiceInfoCallback) {
          runCatching { mgr.unregisterServiceInfoCallback(cb) }
        }
      }
    }
    _scanning.value = false
    releaseMulticastLock()
  }

  fun shutdown() {
    stopDiscovery()
  }

  private fun releaseMulticastLock() {
    runCatching {
      if (multicastLock?.isHeld == true) {
        multicastLock?.release()
      }
    }
    multicastLock = null
  }

  companion object {
    private const val SERVICE_TYPE = "_livingroom._tcp."
    private val sharedNsdExecutor = Executors.newSingleThreadExecutor { r ->
      Thread(r, "lounge-nsd").apply { isDaemon = true }
    }
  }
}
