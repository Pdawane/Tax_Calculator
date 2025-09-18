import Foundation
import CoreLocation
import UserNotifications
import UIKit
import os
import Combine

// MARK: - Protocol
public protocol TripDetectorDelegate: AnyObject {
    func tripDidStart(at location: CLLocation)
    func tripDidStop(at location: CLLocation)
    func didUpdateTripLocation(_ location: CLLocation, speedKmh: Double)
    func geofenceExitDetected(_ location: CLLocation) // Retained for compatibility; no longer used
}

// MARK: - Trip Data Structure
public struct TripPoint: Codable {
    public let latitude: Double
    public let longitude: Double
    public let speed: Double
    public let timestamp: Date
    public let accuracy: Double
    public let tripId: String
}

public final class TripDetector: NSObject, ObservableObject {

    // MARK: - Published Properties
    @Published public private(set) var tripIsActive: Bool = false {
        didSet {
            if tripIsActive != oldValue {
                handleTripStateChange()
            }
        }
    }
    @Published public private(set) var currentSpeed: Double = 0.0
    @Published public private(set) var currentLocation: CLLocation?
    @Published public private(set) var tripStartLocation: CLLocation?
    @Published public private(set) var lastTripStartTime: Date?
    @Published public private(set) var lastTripEndTime: Date?

    // MARK: - Delegate
    public weak var delegate: TripDetectorDelegate?

    // MARK: - Core Managers
    private let locationManager = CLLocationManager()
    private lazy var logger = OSLog(subsystem: Bundle.main.bundleIdentifier ?? "TripDetector", category: "detection")

    // MARK: - Bluetooth Integration
    private var carDeviceManager = CarDeviceManager.shared
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Trip State
    private var lastSignificantLocation: CLLocation?
    private var lowSpeedStartTime: Date?
    private var lowSpeedStartLocation: CLLocation?
    private var speedHistory: [(speed: Double, timestamp: Date)] = []

    // MARK: - SLC Properties
    private var lastSLCLocation: CLLocation?
    private var slcTripDataPoints: [TripPoint] = []

    // MARK: - Trip Data Storage
    private var tripPoints: [TripPoint] = []

    // MARK: - Config Constants
    private let minimumTripSpeed: Double = 5.0
    private let tripEndConfirmationTime: TimeInterval = 300.0 // 5 minutes
    private let maxSpeedHistoryAge: TimeInterval = 60.0
    private let minTripDuration: TimeInterval = 120.0
    private let stopDistanceThreshold: Double = 100.0

    // MARK: - State Keys
    private let tripStateKey = "TripDetectorActive"
    private let tripStartLocationKey = "TripDetectorTripStartLocation"
    private let tripStartTimeKey = "TripDetectorTripStartTime"
    private let lastTripStartTimeKey = "TripDetectorLastTripStartTime"
    private let lastTripEndTimeKey = "TripDetectorLastTripEndTime"
    private let tripPointsKey = "TripDetectorTripPoints"
    private let currentTripIdKey = "TripDetectorCurrentTripId"
    private let lowSpeedStartTimeKey = "TripDetectorLowSpeedStartTime"
    private let lowSpeedStartLocationKey = "TripDetectorLowSpeedStartLocation"
    private let backgroundEnteredTimeKey = "TripDetectorBackgroundEnteredTime"

    private var lastTripPointsSaveTime = Date.distantPast
    private let tripPointsSaveInterval: TimeInterval = 30.0
    private var lastBackgroundLocation: CLLocation?
    private var lastBackgroundCheckTime: Date?

    // MARK: - Background Task
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var logTimer: DispatchSourceTimer?
    private var lastLocation: CLLocation?

    private var currentTripId: String?
    private var isProcessingLocationUpdate = false
    private var lastProcessedLocationTime = Date.distantPast
    private let locationUpdateThrottle: TimeInterval = 2.0

    // MARK: - Bluetooth Trip Properties
    private var pendingBluetoothTripStart = false
    private var bluetoothLocationTimer: Timer?

    // MARK: - Singleton
    public static let shared = TripDetector()

    override private init() {
        super.init()
        setupLocationManager()
        setupNotifications()
        setupBackgroundHandling()
        setupBluetoothDetection()
        setupSLCTripDetection()
        restoreState()
        requestLocationPermissions()
        os_log("TripDetector initialized (Bluetooth-only start/stop + SLC)", log: logger, type: .info)
    }

    deinit {
        cleanup()
    }

    // MARK: - Setup
    private func setupLocationManager() {
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        locationManager.distanceFilter = kCLDistanceFilterNone
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.activityType = .automotiveNavigation
        locationManager.showsBackgroundLocationIndicator = true
    }

    private func setupNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error = error {
                os_log("Notification permission error: %{public}@", log: self.logger, type: .error, error.localizedDescription)
            } else if granted {
                os_log("Notifications authorized", log: self.logger, type: .info)
            }
        }
    }

    private func setupBackgroundHandling() {
        NotificationCenter.default.addObserver(self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appWillEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    // MARK: - Bluetooth Detection Setup
    private func setupBluetoothDetection() {
        carDeviceManager.$currentlyConnectedCarDevice
            .receive(on: DispatchQueue.main)
            .sink { [weak self] (carDevice: CarDevice?) in
                guard let self = self else { return }
                if carDevice != nil {
                    self.handleCarConnected()
                } else {
                    self.handleCarDisconnected()
                }
            }
            .store(in: &cancellables)

        os_log("Bluetooth trip detection setup completed", log: logger, type: .info)
    }

    // MARK: - SLC Detection Setup
    private func setupSLCTripDetection() {
        os_log("SLC trip detection setup completed", log: logger, type: .info)
    }

    // MARK: - Bluetooth Event Handlers
    private func handleCarConnected() {
        guard !tripIsActive else {
            os_log("Car connected but trip already active", log: logger, type: .debug)
            return
        }

        os_log("BLUETOOTH CONNECTED - Starting trip", log: logger, type: .info)

        if let location = getCurrentValidLocation() {
            os_log("Starting trip with existing location", log: logger, type: .info)
            startTrip(at: location)
            sendNotification("Trip Started", "Journey started via Bluetooth")
        } else {
            os_log("No location available - requesting fresh location", log: logger, type: .info)
            requestLocationForBluetoothTripStart()
        }
    }

    private func handleCarDisconnected() {
        guard tripIsActive else {
            os_log("Car disconnected but no active trip", log: logger, type: .debug)
            return
        }

        os_log("BLUETOOTH DISCONNECTED - Stopping trip", log: logger, type: .info)

        let location = currentLocation ?? lastSignificantLocation ?? CLLocation(latitude: 19.0760, longitude: 72.8777)
        stopTrip(at: location)
        sendNotification("Trip Ended", "Journey ended via Bluetooth disconnection")
    }

    // MARK: - Location Utilities for Bluetooth
    private func getCurrentValidLocation() -> CLLocation? {
        if let current = currentLocation,
           abs(current.timestamp.timeIntervalSinceNow) < 300,
           current.horizontalAccuracy > 0 && current.horizontalAccuracy < 1000 {
            return current
        }
        if let lastSig = lastSignificantLocation,
           abs(lastSig.timestamp.timeIntervalSinceNow) < 600,
           lastSig.horizontalAccuracy > 0 && lastSig.horizontalAccuracy < 1000 {
            return lastSig
        }
        if let slcLoc = lastSLCLocation,
           abs(slcLoc.timestamp.timeIntervalSinceNow) < 900 {
            return slcLoc
        }
        return nil
    }

    private func requestLocationForBluetoothTripStart() {
        pendingBluetoothTripStart = true
        locationManager.startUpdatingLocation()
        locationManager.requestLocation()

        bluetoothLocationTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: false) { [weak self] _ in
            self?.handleBluetoothLocationTimeout()
        }

        sendNotification("Car Connected", "Getting location to start trip...")
    }

    private func handleBluetoothLocationTimeout() {
        guard pendingBluetoothTripStart else { return }
        pendingBluetoothTripStart = false
        bluetoothLocationTimer?.invalidate()
        bluetoothLocationTimer = nil

        let fallbackLocation = getCurrentValidLocation() ?? CLLocation(latitude: 19.0760, longitude: 72.8777)

        os_log("Starting trip with fallback location", log: logger, type: .info)
        startTrip(at: fallbackLocation)
        sendNotification("Trip Started", "Journey started via Bluetooth (location approximate)")
    }

    private func requestLocationPermissions() {
        switch locationManager.authorizationStatus {
        case .notDetermined:
            locationManager.requestAlwaysAuthorization()
        case .authorizedWhenInUse:
            locationManager.requestAlwaysAuthorization()
        case .authorizedAlways:
            startLocationServices()
        case .denied, .restricted:
            os_log("Location permission denied", log: logger, type: .error)
            sendNotification("Permission Required", "\"Always\" location access needed for trip detection")
        @unknown default:
            os_log("Unknown location authorization status", log: logger, type: .error)
        }
    }

    private func startLocationServices() {
        guard locationManager.authorizationStatus == .authorizedAlways else {
            os_log("Always location permission required", log: logger, type: .error)
            return
        }

        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.pausesLocationUpdatesAutomatically = false

        locationManager.startUpdatingLocation()
        locationManager.startMonitoringSignificantLocationChanges()

        os_log("Location services started (GPS + SLC)", log: logger, type: .info)
    }

    // MARK: - Public Methods
    public func getCurrentTripDuration() -> TimeInterval? {
        guard tripIsActive, let startTime = UserDefaults.standard.object(forKey: tripStartTimeKey) as? Date else {
            return nil
        }
        return Date().timeIntervalSince(startTime)
    }

    public func getCurrentTripPoints() -> [TripPoint] {
        return tripPoints
    }

    // MARK: - Process Location
    private func processNewLocation(_ location: CLLocation) {
        let now = Date()
        guard now.timeIntervalSince(lastProcessedLocationTime) >= locationUpdateThrottle else {
            return
        }
        guard !isProcessingLocationUpdate else {
            os_log("Already processing location update, skipping", log: logger, type: .debug)
            return
        }

        isProcessingLocationUpdate = true
        defer { isProcessingLocationUpdate = false }

        lastProcessedLocationTime = now

        guard location.horizontalAccuracy > 0 && location.horizontalAccuracy < 1000 else {
            os_log("Poor location accuracy: %.1f m", log: logger, type: .default, location.horizontalAccuracy)
            return
        }
        guard abs(location.timestamp.timeIntervalSinceNow) < 300 else {
            os_log("Old location filtered out", log: logger, type: .default)
            return
        }

        currentLocation = location
        updateSpeed(from: location)
        lastSLCLocation = location

        if tripIsActive {
            saveTripPoint(location: location, speed: currentSpeed)
            handleTripLocationUpdate(location)
            os_log("Trip data logged: %.6f, %.6f @ %.1f km/h", log: logger, type: .debug,
                   location.coordinate.latitude, location.coordinate.longitude, currentSpeed)
        }

        lastSignificantLocation = location
        logAppState("Location Processed")
        UserDefaults.standard.set(Date(), forKey: "TripDetectorLastLocationUpdate")
    }

    private func updateSpeed(from location: CLLocation) {
        let speedThresholdForZero = 0.5 // km/h
        var calculatedSpeed: Double

        if location.speed >= 0 {
            let gpsSpeedKmh = location.speed * 3.6
            calculatedSpeed = gpsSpeedKmh >= speedThresholdForZero ? gpsSpeedKmh : 0.0
        } else if let lastLoc = lastSignificantLocation {
            let timeInterval = location.timestamp.timeIntervalSince(lastLoc.timestamp)
            if timeInterval > 0 && timeInterval < 300 {
                let distance = location.distance(from: lastLoc)
                let calcSpeed = (distance / timeInterval) * 3.6
                calculatedSpeed = calcSpeed >= speedThresholdForZero ? calcSpeed : 0.0
            } else {
                calculatedSpeed = 0.0
            }
        } else {
            calculatedSpeed = 0.0
        }

        speedHistory.append((speed: calculatedSpeed, timestamp: Date()))

        let cutoffTime = Date().addingTimeInterval(-maxSpeedHistoryAge)
        speedHistory.removeAll { $0.timestamp < cutoffTime }

        let alpha = 0.3
        var smoothedSpeed = currentSpeed
        if let latestSpeed = speedHistory.last?.speed {
            smoothedSpeed = alpha * latestSpeed + (1 - alpha) * smoothedSpeed
        } else {
            smoothedSpeed = calculatedSpeed
        }

        currentSpeed = smoothedSpeed
        lastSignificantLocation = location

        os_log("Speed updated: %.1f km/h (raw: %.1f)", log: logger, type: .debug, currentSpeed, calculatedSpeed)
    }

    // MARK: - Trip Data Persistence
    private func saveTripPoint(location: CLLocation, speed: Double) {
        guard let tripId = currentTripId else { return }

        let tripPoint = TripPoint(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            speed: speed,
            timestamp: Date(),
            accuracy: location.horizontalAccuracy,
            tripId: tripId
        )

        tripPoints.append(tripPoint)
        slcTripDataPoints.append(tripPoint)
        saveTripPointsToStorage()

        os_log("Trip point saved: %.6f, %.6f @ %.1f km/h (accuracy: %.1fm)",
               log: logger, type: .debug,
               location.coordinate.latitude, location.coordinate.longitude, speed, location.horizontalAccuracy)
    }

    private func saveTripPointsToStorage() {
        let now = Date()
        guard now.timeIntervalSince(lastTripPointsSaveTime) >= tripPointsSaveInterval else {
            return
        }
        lastTripPointsSaveTime = now

        let pointsCopy = self.tripPoints
        DispatchQueue.global(qos: .background).async {
            if let encoded = try? JSONEncoder().encode(pointsCopy) {
                UserDefaults.standard.set(encoded, forKey: self.tripPointsKey)
                os_log("%d trip points saved to storage", log: self.logger, type: .debug, pointsCopy.count)
            } else {
                os_log("Failed to encode trip points", log: self.logger, type: .error)
            }
        }
    }

    private func loadTripPointsFromStorage() {
        if let data = UserDefaults.standard.data(forKey: tripPointsKey),
           let points = try? JSONDecoder().decode([TripPoint].self, from: data) {
            tripPoints = points
            os_log("Loaded %d trip points from storage", log: logger, type: .info, points.count)
        }
    }

    private func clearTripPointsFromStorage() {
        UserDefaults.standard.removeObject(forKey: tripPointsKey)
        tripPoints.removeAll()
        slcTripDataPoints.removeAll()
    }

    // MARK: - Trip Control
    public func startTrip(at location: CLLocation) {
        guard !tripIsActive else {
            os_log("Trip start ignored - already active", log: logger, type: .default)
            return
        }

        currentTripId = UUID().uuidString
        tripIsActive = true
        tripStartLocation = location
        lastTripStartTime = Date()
        lowSpeedStartTime = nil
        lowSpeedStartLocation = nil
        tripPoints.removeAll()
        slcTripDataPoints.removeAll()

        UserDefaults.standard.set(Date(), forKey: tripStartTimeKey)
        UserDefaults.standard.set(currentTripId, forKey: currentTripIdKey)
        UserDefaults.standard.synchronize()

        saveTripPoint(location: location, speed: currentSpeed)

        os_log("TRIP STARTED at %.1f km/h, location: %.6f, %.6f",
               log: logger, type: .info, currentSpeed, location.coordinate.latitude, location.coordinate.longitude)

        sendNotification("Trip Started", "Your journey is being tracked at \(String(format: "%.1f", currentSpeed)) km/h")
        delegate?.tripDidStart(at: location)
        startLoggingTimer()
    }

    private func handleTripLocationUpdate(_ location: CLLocation) {
        delegate?.didUpdateTripLocation(location, speedKmh: currentSpeed)

        if currentSpeed <= minimumTripSpeed {
            if lowSpeedStartTime == nil {
                lowSpeedStartTime = Date()
                lowSpeedStartLocation = location
                os_log("Low speed period started", log: logger, type: .debug)
            } else if let startTime = lowSpeedStartTime, let startLocation = lowSpeedStartLocation {
                let elapsed = Date().timeIntervalSince(startTime)
                let distanceMoved = location.distance(from: startLocation)

                os_log("Low speed timer: %.0f seconds elapsed, distance moved: %.1f m",
                       log: logger, type: .info, elapsed, distanceMoved)

                if elapsed >= tripEndConfirmationTime && distanceMoved < stopDistanceThreshold {
                    os_log("Low speed period met trip end conditions, stopping trip", log: logger, type: .info)
                    stopTrip(at: location)
                }
            }
        } else {
            if lowSpeedStartTime != nil {
                os_log("Speed above threshold, resetting low speed timer", log: logger, type: .info)
                lowSpeedStartTime = nil
                lowSpeedStartLocation = nil
            }
        }
    }

    public func stopTrip(at location: CLLocation) {
        guard tripIsActive else { return }

        startBackgroundTask()

        saveTripPoint(location: location, speed: currentSpeed)

        tripIsActive = false
        lastTripEndTime = Date()
        lowSpeedStartTime = nil
        lowSpeedStartLocation = nil

        var tripDuration: TimeInterval = 0
        if let startTime = UserDefaults.standard.object(forKey: tripStartTimeKey) as? Date {
            tripDuration = Date().timeIntervalSince(startTime)
        }

        os_log("TRIP STOPPED after %.1f minutes, Points: %d, SLC backup: %d",
               log: logger, type: .info, tripDuration / 60.0, tripPoints.count, slcTripDataPoints.count)

        saveTripPointsToStorage()

        sendNotification("Trip Ended", "Journey completed after \(String(format: "%.1f", tripDuration / 60.0)) minutes")
        delegate?.tripDidStop(at: location)

        currentTripId = nil
        UserDefaults.standard.removeObject(forKey: currentTripIdKey)
        stopLoggingTimer()
        slcTripDataPoints.removeAll()

        endBackgroundTask()
    }

    // MARK: - Background Handling
    @objc private func appDidEnterBackground() {
        os_log("App entered background - Trip Active: %{public}@", log: logger, type: .info, tripIsActive ? "YES" : "NO")
        startBackgroundTask()

        if let lowSpeedTime = lowSpeedStartTime, let lowSpeedLoc = lowSpeedStartLocation {
            UserDefaults.standard.set(lowSpeedTime, forKey: lowSpeedStartTimeKey)
            UserDefaults.standard.set(Date(), forKey: backgroundEnteredTimeKey)

            if let data = try? NSKeyedArchiver.archivedData(withRootObject: lowSpeedLoc, requiringSecureCoding: true) {
                UserDefaults.standard.set(data, forKey: lowSpeedStartLocationKey)
            }
        }
    }

    @objc private func appWillEnterForeground() {
        os_log("App entering foreground - Trip Active: %{public}@", log: logger, type: .info, tripIsActive ? "YES" : "NO")
        endBackgroundTask()

        if let savedLowSpeedTime = UserDefaults.standard.object(forKey: lowSpeedStartTimeKey) as? Date,
           let bgTime = UserDefaults.standard.object(forKey: backgroundEnteredTimeKey) as? Date {

            if let data = UserDefaults.standard.data(forKey: lowSpeedStartLocationKey),
               let savedLocation = try? NSKeyedUnarchiver.unarchivedObject(ofClass: CLLocation.self, from: data) {
                lowSpeedStartLocation = savedLocation
            }

            let timeInBackground = Date().timeIntervalSince(bgTime)
            let totalElapsed = Date().timeIntervalSince(savedLowSpeedTime) + timeInBackground

            if currentSpeed <= minimumTripSpeed,
               let startLocation = lowSpeedStartLocation,
               let currentLoc = currentLocation {
                let distanceMoved = currentLoc.distance(from: startLocation)

                if totalElapsed >= tripEndConfirmationTime, distanceMoved < stopDistanceThreshold {
                    if let location = currentLocation {
                        stopTrip(at: location)
                    }
                    lowSpeedStartTime = nil
                    lowSpeedStartLocation = nil
                } else {
                    lowSpeedStartTime = savedLowSpeedTime
                }
            } else {
                lowSpeedStartTime = nil
                lowSpeedStartLocation = nil
            }
        }

        UserDefaults.standard.removeObject(forKey: lowSpeedStartTimeKey)
        UserDefaults.standard.removeObject(forKey: lowSpeedStartLocationKey)
        UserDefaults.standard.removeObject(forKey: backgroundEnteredTimeKey)

        refreshTripState()
    }

    private func refreshTripState() {
        let savedTripActive = UserDefaults.standard.bool(forKey: tripStateKey)
        if savedTripActive != tripIsActive {
            os_log("Trip state mismatch detected - Syncing", log: logger, type: .info)
            tripIsActive = savedTripActive

            if tripIsActive {
                loadTripPointsFromStorage()
                if let tripId = UserDefaults.standard.string(forKey: currentTripIdKey) {
                    currentTripId = tripId
                }
            }
        }
    }

    private func startBackgroundTask() {
        endBackgroundTask()

        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "TripDetection") { [weak self] in
            os_log("Background task expiring - saving state", log: self?.logger ?? OSLog.default, type: .info)
            if let self = self, self.tripIsActive {
                self.saveState()
                self.saveTripPointsToStorage()
            }
            self?.endBackgroundTask()
        }

        if backgroundTaskID == .invalid {
            os_log("Failed to start background task", log: logger, type: .error)
        } else {
            os_log("Background task started", log: logger, type: .info)
        }
    }

    private func endBackgroundTask() {
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
            os_log("Background task ended", log: logger, type: .info)
        }
    }

    // MARK: - State Persistence
    private func handleTripStateChange() {
        saveState()
        os_log("Trip state changed - Saved to storage: %{public}@", log: logger, type: .info, tripIsActive ? "ACTIVE" : "INACTIVE")
    }

    private func saveState() {
        UserDefaults.standard.set(tripIsActive, forKey: tripStateKey)

        if let startLocation = tripStartLocation,
           let data = try? NSKeyedArchiver.archivedData(withRootObject: startLocation, requiringSecureCoding: true) {
            UserDefaults.standard.set(data, forKey: tripStartLocationKey)
        }

        if let startTime = lastTripStartTime {
            UserDefaults.standard.set(startTime, forKey: lastTripStartTimeKey)
        }

        if let endTime = lastTripEndTime {
            UserDefaults.standard.set(endTime, forKey: lastTripEndTimeKey)
        }

        UserDefaults.standard.synchronize()
    }

    private func restoreState() {
        let wasActive = UserDefaults.standard.bool(forKey: tripStateKey)

        if wasActive {
            if let startTime = UserDefaults.standard.object(forKey: tripStartTimeKey) as? Date {
                let elapsedSinceStart = Date().timeIntervalSince(startTime)
                let maxTripDuration: TimeInterval = 86400

                let lastUpdateTime = UserDefaults.standard.object(forKey: "TripDetectorLastLocationUpdate") as? Date
                let maxAllowedInactivity: TimeInterval = 15 * 60

                let isStale: Bool
                if let lastUpdate = lastUpdateTime {
                    let inactivity = Date().timeIntervalSince(lastUpdate)
                    isStale = elapsedSinceStart > maxTripDuration || inactivity > maxAllowedInactivity
                } else {
                    isStale = elapsedSinceStart > maxTripDuration
                }

                if isStale {
                    clearTripState()
                    os_log("Stale trip detected and cleared during restore", log: logger, type: .info)
                    return
                }

                tripIsActive = true

                if let data = UserDefaults.standard.data(forKey: tripStartLocationKey),
                   let location = try? NSKeyedUnarchiver.unarchivedObject(ofClass: CLLocation.self, from: data) {
                    tripStartLocation = location
                }

                currentTripId = UserDefaults.standard.string(forKey: currentTripIdKey)
                loadTripPointsFromStorage()

                os_log("Active trip restored with %d points", log: logger, type: .info, tripPoints.count)
            } else {
                clearTripState()
            }
        }

        if let startTime = UserDefaults.standard.object(forKey: lastTripStartTimeKey) as? Date {
            lastTripStartTime = startTime
        }

        if let endTime = UserDefaults.standard.object(forKey: lastTripEndTimeKey) as? Date {
            lastTripEndTime = endTime
        }
    }

    private func clearTripState() {
        UserDefaults.standard.removeObject(forKey: tripStateKey)
        UserDefaults.standard.removeObject(forKey: tripStartTimeKey)
        UserDefaults.standard.removeObject(forKey: tripStartLocationKey)
        UserDefaults.standard.removeObject(forKey: currentTripIdKey)
        clearTripPointsFromStorage()
        tripStartLocation = nil
        currentTripId = nil
    }

    // MARK: - Test Methods
    public func testBluetoothConnection(connected: Bool) {
        os_log("Testing Bluetooth %{public}@", log: logger, type: .info, connected ? "CONNECTED" : "DISCONNECTED")
        if connected {
            handleCarConnected()
        } else {
            handleCarDisconnected()
        }
    }

    // MARK: - Background Launch Handler
    public func handleBackgroundLocationLaunch() {
        os_log("Background SLC launch detected", log: logger, type: .info)
        restoreState()

        if locationManager.authorizationStatus == .authorizedAlways {
            locationManager.startMonitoringSignificantLocationChanges()
            locationManager.startUpdatingLocation()
        }

        sendNotification("Background Update", "App processing location changes")
    }

    // MARK: - AppDelegate Helpers
    public func resetBackgroundLaunchFlag() {
        UserDefaults.standard.removeObject(forKey: "TripDetectorBackgroundLaunch")
        os_log("Background launch flag reset", log: logger, type: .info)
    }

    public func testCarConnection(connected: Bool) {
        os_log("Testing car connection %{public}@", log: logger, type: .info, connected ? "CONNECTED" : "DISCONNECTED")
        testBluetoothConnection(connected: connected)
    }

    // MARK: - Utilities
    private func sendNotification(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.badge = 1

        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                os_log("Notification error: %{public}@", log: self.logger, type: .error, error.localizedDescription)
            }
        }
    }

    private func cleanup() {
        NotificationCenter.default.removeObserver(self)
        endBackgroundTask()
        locationManager.stopUpdatingLocation()
        locationManager.stopMonitoringSignificantLocationChanges()
        locationManager.monitoredRegions.forEach { locationManager.stopMonitoring(for: $0) }
        bluetoothLocationTimer?.invalidate()
        cancellables.removeAll()
    }

    private func logAppState(_ context: String) {
        let stateDescription: String
        switch UIApplication.shared.applicationState {
        case .active:
            stateDescription = "Active (Foreground)"
        case .inactive:
            stateDescription = "Inactive (Transitioning)"
        case .background:
            stateDescription = "Background"
        @unknown default:
            stateDescription = "Unknown"
        }

        let tripStateString = tripIsActive ? "ACTIVE" : "INACTIVE"
        os_log("App State: %{public}@ - %{public}@ - Trip: %{public}@ - Points: %d",
               log: logger, type: .debug, context, stateDescription, tripStateString, tripPoints.count)
    }

    private func startLoggingTimer() {
        stopLoggingTimer()

        let queue = DispatchQueue(label: "trip.logging.timer", qos: .background)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 2.0)

        timer.setEventHandler { [weak self] in
            guard let self = self, self.tripIsActive else { return }
            if let location = self.currentLocation {
                DispatchQueue.main.async {
                    self.delegate?.didUpdateTripLocation(location, speedKmh: self.currentSpeed)
                }
            }
        }

        timer.resume()
        logTimer = timer
    }

    private func stopLoggingTimer() {
        logTimer?.cancel()
        logTimer = nil
    }

    private func resetProcessingFlags() {
        isProcessingLocationUpdate = false
        lastProcessedLocationTime = Date.distantPast
    }

    public func resetIfStuck() {
        if isProcessingLocationUpdate {
            let stuckTime = Date().timeIntervalSince(lastProcessedLocationTime)
            if stuckTime > 30.0 {
                os_log("Resetting stuck processing flags", log: logger, type: .error)
                resetProcessingFlags()
            }
        }
    }
}

// MARK: - Location Manager Delegate
extension TripDetector: CLLocationManagerDelegate {

    public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }

        os_log("Location update: %.6f, %.6f (accuracy: %.1fm)",
               log: logger, type: .info, location.coordinate.latitude, location.coordinate.longitude, location.horizontalAccuracy)

        if pendingBluetoothTripStart {
            pendingBluetoothTripStart = false
            bluetoothLocationTimer?.invalidate()
            bluetoothLocationTimer = nil

            os_log("Starting Bluetooth trip with fresh location", log: logger, type: .info)
            startTrip(at: location)
            sendNotification("Trip Started", "Journey started via Bluetooth")
            return
        }

        processNewLocation(location)
    }

    // Geofence callbacks are NO-OPs (geofences disabled)
    public func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) { }
    public func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) { }
    public func locationManager(_ manager: CLLocationManager, didStartMonitoringFor region: CLRegion) { }
    public func locationManager(_ manager: CLLocationManager, didDetermineState state: CLRegionState, for region: CLRegion) { }
    public func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error) { }

    public func locationManager(_ manager: CLLocationManager, didChangeAuthorization status: CLAuthorizationStatus) {
        os_log("Authorization changed: %d", log: logger, type: .info, status.rawValue)

        switch status {
        case .authorizedAlways:
            startLocationServices()
        case .authorizedWhenInUse:
            manager.requestAlwaysAuthorization()
        case .denied, .restricted:
            os_log("Location permission denied", log: logger, type: .error)
            sendNotification("Permission Required", "Trip detection requires \"Always\" location access")
        case .notDetermined:
            manager.requestAlwaysAuthorization()
        @unknown default:
            os_log("Unknown authorization status", log: logger, type: .error)
        }
    }

    public func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        os_log("Location error: %{public}@", log: logger, type: .error, error.localizedDescription)

        if pendingBluetoothTripStart {
            os_log("Location error during Bluetooth trip start, using fallback", log: logger, type: .info)
            handleBluetoothLocationTimeout()
        }

        if let clError = error as? CLError {
            switch clError.code {
            case .locationUnknown:
                break
            case .denied:
                sendNotification("Location Access Denied", "Enable \"Always\" location access in Settings")
            default:
                break
            }
        }
    }
}

// MARK: - Extensions for trip state management
extension TripDetector {
    public func syncTripState(with delegate: TripDetectorDelegate?) {
        guard let delegate = delegate else { return }
        DispatchQueue.main.async {
            let detectorActive = self.tripIsActive
            os_log("State sync - Detector: %{public}@", log: self.logger, type: .info, detectorActive ? "Active" : "Inactive")
        }
    }

    public func forceStopTrip() {
        guard tripIsActive else {
            os_log("Force stop ignored - no active trip", log: logger, type: .info)
            return
        }

        if let location = currentLocation ?? lastSignificantLocation {
            os_log("Force stopping trip at location", log: logger, type: .info)
            stopTrip(at: location)
        } else {
            os_log("Force stopping trip without location", log: logger, type: .info)
            tripIsActive = false
            delegate?.tripDidStop(at: CLLocation(latitude: 0, longitude: 0))
        }
    }

    public func shouldStartTrip() -> Bool {
        return !tripIsActive
    }
}

