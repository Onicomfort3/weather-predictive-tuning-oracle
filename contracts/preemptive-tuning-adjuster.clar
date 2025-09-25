;; Preemptive Tuning Adjuster
;; Automated system that gradually adjusts instrument tuning in anticipation of weather changes,
;; ensuring perfect pitch regardless of conditions.

;; constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_NOT_AUTHORIZED (err u2001))
(define-constant ERR_INVALID_ADJUSTMENT (err u2002))
(define-constant ERR_INSTRUMENT_NOT_FOUND (err u2003))
(define-constant ERR_SCHEDULE_NOT_FOUND (err u2004))
(define-constant ERR_INVALID_PARAMETERS (err u2005))
(define-constant ERR_ADJUSTMENT_IN_PROGRESS (err u2006))
(define-constant MAX_INSTRUMENTS u50)
(define-constant MAX_ADJUSTMENT_CENTS 100) ;; Maximum adjustment in cents
(define-constant MIN_ADJUSTMENT_CENTS -100) ;; Minimum adjustment in cents
(define-constant ADJUSTMENT_PRECISION u100) ;; Precision factor for calculations
(define-constant DEFAULT_ADJUSTMENT_RATE u5) ;; Default adjustment rate per hour
(define-constant MAX_SCHEDULE_ENTRIES u72) ;; 72 hours worth of adjustments
(define-constant CLARINET_BASE_FREQUENCY u44440) ;; 444.0 Hz * 100 for precision

;; data maps and vars
(define-map registered-instruments
    { instrument-id: uint }
    {
        owner: principal,
        instrument-type: (string-ascii 20),
        serial-number: (string-ascii 30),
        current-tuning: int,      ;; Current tuning in cents
        target-tuning: int,       ;; Target tuning in cents
        adjustment-rate: uint,    ;; Cents per hour adjustment rate
        last-adjustment: uint,    ;; Block height of last adjustment
        active: bool,
        calibration-date: uint
    }
)

(define-map tuning-schedules
    { schedule-id: uint }
    {
        instrument-id: uint,
        created-at: uint,
        schedule-type: (string-ascii 15), ;; "gradual", "immediate", "scheduled"
        adjustments: (list 72 { time: uint, adjustment: int, applied: bool }),
        total-adjustment: int,
        estimated-duration: uint,
        priority: uint,           ;; 1-10, higher = more urgent
        weather-prediction-id: uint
    }
)

(define-map tuning-history
    { history-id: uint }
    {
        instrument-id: uint,
        timestamp: uint,
        previous-tuning: int,
        new-tuning: int,
        adjustment-amount: int,
        weather-conditions: { temperature: int, humidity: uint, pressure: uint },
        adjustment-reason: (string-ascii 30),
        success: bool
    }
)

(define-map environmental-compensation
    { compensation-id: uint }
    {
        temperature-coefficient: int, ;; Cents per degree Celsius * 100
        humidity-coefficient: int,    ;; Cents per percent humidity * 100
        pressure-coefficient: int,    ;; Cents per hPa * 100
        altitude-coefficient: int,    ;; Cents per meter altitude * 100
        created-at: uint,
        instrument-type: (string-ascii 20)
    }
)

(define-map performance-metrics
    { metric-id: uint }
    {
        instrument-id: uint,
        measurement-period: uint,
        pitch-stability: uint,    ;; Percentage stability
        tuning-accuracy: uint,    ;; Percentage accuracy
        adjustment-efficiency: uint, ;; Success rate of adjustments
        user-satisfaction: uint,  ;; User rating 1-100
        total-adjustments: uint,
        recorded-at: uint
    }
)

(define-data-var next-instrument-id uint u1)
(define-data-var next-schedule-id uint u1)
(define-data-var next-history-id uint u1)
(define-data-var next-compensation-id uint u1)
(define-data-var next-metric-id uint u1)
(define-data-var active-instruments-count uint u0)
(define-data-var total-adjustments-made uint u0)
(define-data-var system-adjustment-rate uint u5) ;; Default 5 cents per hour
(define-data-var auto-adjustment-enabled bool true)
(define-data-var contract-admin principal CONTRACT_OWNER)
(define-data-var maintenance-mode bool false)

;; private functions
(define-private (abs (a int))
    (if (< a 0) (- 0 a) a)
)

(define-private (is-authorized (caller principal))
    (or (is-eq caller (var-get contract-admin)) (is-eq caller CONTRACT_OWNER))
)

(define-private (is-instrument-owner (caller principal) (instrument-id uint))
    (match (map-get? registered-instruments { instrument-id: instrument-id })
        instrument-data (or 
            (is-eq caller (get owner instrument-data))
            (is-authorized caller)
        )
        false
    )
)

(define-private (validate-adjustment (adjustment int))
    (and 
        (>= adjustment MIN_ADJUSTMENT_CENTS) 
        (<= adjustment MAX_ADJUSTMENT_CENTS)
    )
)

(define-private (calculate-frequency-adjustment (cents int) (base-frequency uint))
    ;; Calculate frequency change: f = f0 * 2^(cents/1200)
    ;; Approximation: f ~= f0 * (1 + cents/1731) for small adjustments
    (let (
        (adjustment-factor (/ (* cents 100) 1731)) ;; Simplified calculation
        (frequency-change (/ (* (to-int base-frequency) adjustment-factor) 100))
    )
        (+ (to-int base-frequency) frequency-change)
    )
)

(define-private (calculate-gradual-adjustment 
    (current-tuning int) 
    (target-tuning int) 
    (rate uint) 
    (time-elapsed uint)
)
    ;; Calculate how much to adjust based on rate and time elapsed
    (let (
        (total-adjustment (- target-tuning current-tuning))
        (max-adjustment (/ (* (to-int rate) (to-int time-elapsed)) 100))
    )
        (if (>= (abs total-adjustment) max-adjustment)
            (if (> total-adjustment 0)
                max-adjustment
                (- 0 max-adjustment)
            )
            total-adjustment
        )
    )
)

(define-private (calculate-environmental-impact 
    (temp-change int) 
    (humidity-change int) 
    (pressure-change int)
    (instrument-type (string-ascii 20))
)
    ;; Calculate total environmental impact on tuning
    ;; Wood instruments are more sensitive to humidity
    ;; Metal instruments are more sensitive to temperature
    (let (
        (base-temp-impact (* temp-change 34))    ;; 3.4 cents per degree * 10
        (base-humidity-impact (* humidity-change 18)) ;; 1.8 cents per 10% humidity * 10  
        (base-pressure-impact (* pressure-change 21))  ;; 2.1 cents per 10 hPa * 10
        
        ;; Adjust based on instrument material
        (material-factor (if (is-eq instrument-type "wood-clarinet")
                            { temp: u8, humidity: u15, pressure: u10 }
                            { temp: u12, humidity: u8, pressure: u10 }))
    )
        (/ (+ 
            (* base-temp-impact (to-int (get temp material-factor)))
            (* base-humidity-impact (to-int (get humidity material-factor)))
            (* base-pressure-impact (to-int (get pressure material-factor)))
        ) 10)
    )
)

(define-private (generate-adjustment-schedule 
    (current-tuning int) 
    (target-tuning int) 
    (hours uint)
    (priority uint)
)
    ;; Generate a list of gradual adjustments over time
    (let (
        (total-adjustment (- target-tuning current-tuning))
        (adjustment-per-hour (/ total-adjustment (to-int hours)))
        (current-time stacks-block-height)
    )
        ;; Simplified schedule generation - in practice would be more sophisticated
        (list 
            { time: (+ current-time u144), adjustment: adjustment-per-hour, applied: false }
            { time: (+ current-time u288), adjustment: adjustment-per-hour, applied: false }
            { time: (+ current-time u432), adjustment: adjustment-per-hour, applied: false }
            { time: (+ current-time u576), adjustment: adjustment-per-hour, applied: false }
            { time: (+ current-time u720), adjustment: adjustment-per-hour, applied: false }
        )
    )
)

;; public functions
(define-public (register-instrument 
    (instrument-type (string-ascii 20))
    (serial-number (string-ascii 30))
    (initial-tuning int)
)
    (let (
        (instrument-id (var-get next-instrument-id))
    )
        (asserts! (< (var-get active-instruments-count) MAX_INSTRUMENTS) ERR_INVALID_PARAMETERS)
        (asserts! (validate-adjustment initial-tuning) ERR_INVALID_ADJUSTMENT)
        
        (map-set registered-instruments
            { instrument-id: instrument-id }
            {
                owner: tx-sender,
                instrument-type: instrument-type,
                serial-number: serial-number,
                current-tuning: initial-tuning,
                target-tuning: initial-tuning,
                adjustment-rate: DEFAULT_ADJUSTMENT_RATE,
                last-adjustment: stacks-block-height,
                active: true,
                calibration-date: stacks-block-height
            }
        )
        
        (var-set next-instrument-id (+ instrument-id u1))
        (var-set active-instruments-count (+ (var-get active-instruments-count) u1))
        
        (ok instrument-id)
    )
)

(define-public (set-target-tuning (instrument-id uint) (target-tuning int) (adjustment-type (string-ascii 15)))
    (let (
        (current-time stacks-block-height)
    )
        (asserts! (is-instrument-owner tx-sender instrument-id) ERR_NOT_AUTHORIZED)
        (asserts! (validate-adjustment target-tuning) ERR_INVALID_ADJUSTMENT)
        (asserts! (not (var-get maintenance-mode)) ERR_ADJUSTMENT_IN_PROGRESS)
        
        (match (map-get? registered-instruments { instrument-id: instrument-id })
            instrument-data (begin
                (map-set registered-instruments
                    { instrument-id: instrument-id }
                    (merge instrument-data { 
                        target-tuning: target-tuning,
                        last-adjustment: current-time
                    })
                )
                
                ;; Create adjustment schedule
                (let (
                    (schedule-id (var-get next-schedule-id))
                    (adjustment-schedule (generate-adjustment-schedule 
                        (get current-tuning instrument-data)
                        target-tuning
                        u12 ;; 12 hours default
                        u5  ;; Medium priority
                    ))
                )
                    (map-set tuning-schedules
                        { schedule-id: schedule-id }
                        {
                            instrument-id: instrument-id,
                            created-at: current-time,
                            schedule-type: adjustment-type,
                            adjustments: adjustment-schedule,
                            total-adjustment: (- target-tuning (get current-tuning instrument-data)),
                            estimated-duration: u12,
                            priority: u5,
                            weather-prediction-id: u0
                        }
                    )
                    
                    (var-set next-schedule-id (+ schedule-id u1))
                    
                    (ok schedule-id)
                )
            )
            ERR_INSTRUMENT_NOT_FOUND
        )
    )
)

(define-public (apply-adjustment (instrument-id uint) (adjustment-amount int) (reason (string-ascii 30)))
    (let (
        (current-time stacks-block-height)
        (history-id (var-get next-history-id))
    )
        (asserts! (is-instrument-owner tx-sender instrument-id) ERR_NOT_AUTHORIZED)
        (asserts! (validate-adjustment adjustment-amount) ERR_INVALID_ADJUSTMENT)
        
        (match (map-get? registered-instruments { instrument-id: instrument-id })
            instrument-data (let (
                (current-tuning (get current-tuning instrument-data))
                (new-tuning (+ current-tuning adjustment-amount))
            )
                (asserts! (validate-adjustment new-tuning) ERR_INVALID_ADJUSTMENT)
                
                ;; Record adjustment history
                (map-set tuning-history
                    { history-id: history-id }
                    {
                        instrument-id: instrument-id,
                        timestamp: current-time,
                        previous-tuning: current-tuning,
                        new-tuning: new-tuning,
                        adjustment-amount: adjustment-amount,
                        weather-conditions: { temperature: 20, humidity: u65, pressure: u1013 },
                        adjustment-reason: reason,
                        success: true
                    }
                )
                
                ;; Update instrument tuning
                (map-set registered-instruments
                    { instrument-id: instrument-id }
                    (merge instrument-data {
                        current-tuning: new-tuning,
                        last-adjustment: current-time
                    })
                )
                
                (var-set next-history-id (+ history-id u1))
                (var-set total-adjustments-made (+ (var-get total-adjustments-made) u1))
                
                (ok new-tuning)
            )
            ERR_INSTRUMENT_NOT_FOUND
        )
    )
)

(define-public (create-environmental-compensation 
    (instrument-type (string-ascii 20))
    (temp-coeff int)
    (humidity-coeff int)
    (pressure-coeff int)
    (altitude-coeff int)
)
    (let (
        (compensation-id (var-get next-compensation-id))
    )
        (asserts! (is-authorized tx-sender) ERR_NOT_AUTHORIZED)
        
        (map-set environmental-compensation
            { compensation-id: compensation-id }
            {
                temperature-coefficient: temp-coeff,
                humidity-coefficient: humidity-coeff,
                pressure-coefficient: pressure-coeff,
                altitude-coefficient: altitude-coeff,
                created-at: stacks-block-height,
                instrument-type: instrument-type
            }
        )
        
        (var-set next-compensation-id (+ compensation-id u1))
        
        (ok compensation-id)
    )
)

(define-public (execute-scheduled-adjustments (schedule-id uint))
    (let (
        (current-time stacks-block-height)
    )
        (asserts! (is-authorized tx-sender) ERR_NOT_AUTHORIZED)
        
        (match (map-get? tuning-schedules { schedule-id: schedule-id })
            schedule-data (let (
                (instrument-id (get instrument-id schedule-data))
            )
                (asserts! (is-some (map-get? registered-instruments { instrument-id: instrument-id })) ERR_INSTRUMENT_NOT_FOUND)
                
                ;; In a full implementation, this would iterate through the schedule
                ;; and apply pending adjustments based on current time
                
                (ok true)
            )
            ERR_SCHEDULE_NOT_FOUND
        )
    )
)

(define-public (record-performance-metrics 
    (instrument-id uint)
    (pitch-stability uint)
    (tuning-accuracy uint)
    (user-satisfaction uint)
)
    (let (
        (metric-id (var-get next-metric-id))
    )
        (asserts! (is-instrument-owner tx-sender instrument-id) ERR_NOT_AUTHORIZED)
        
        (map-set performance-metrics
            { metric-id: metric-id }
            {
                instrument-id: instrument-id,
                measurement-period: u24, ;; 24 hours
                pitch-stability: pitch-stability,
                tuning-accuracy: tuning-accuracy,
                adjustment-efficiency: u85, ;; Placeholder
                user-satisfaction: user-satisfaction,
                total-adjustments: (var-get total-adjustments-made),
                recorded-at: stacks-block-height
            }
        )
        
        (var-set next-metric-id (+ metric-id u1))
        
        (ok metric-id)
    )
)

(define-public (calibrate-instrument (instrument-id uint))
    (begin
        (asserts! (is-instrument-owner tx-sender instrument-id) ERR_NOT_AUTHORIZED)
        
        (match (map-get? registered-instruments { instrument-id: instrument-id })
            instrument-data (begin
                (map-set registered-instruments
                    { instrument-id: instrument-id }
                    (merge instrument-data {
                        calibration-date: stacks-block-height,
                        current-tuning: 0, ;; Reset to baseline
                        target-tuning: 0
                    })
                )
                (ok true)
            )
            ERR_INSTRUMENT_NOT_FOUND
        )
    )
)

(define-public (set-adjustment-rate (instrument-id uint) (new-rate uint))
    (begin
        (asserts! (is-instrument-owner tx-sender instrument-id) ERR_NOT_AUTHORIZED)
        (asserts! (<= new-rate u20) ERR_INVALID_PARAMETERS) ;; Max 20 cents per hour
        
        (match (map-get? registered-instruments { instrument-id: instrument-id })
            instrument-data (begin
                (map-set registered-instruments
                    { instrument-id: instrument-id }
                    (merge instrument-data { adjustment-rate: new-rate })
                )
                (ok true)
            )
            ERR_INSTRUMENT_NOT_FOUND
        )
    )
)

(define-public (toggle-auto-adjustment)
    (begin
        (asserts! (is-authorized tx-sender) ERR_NOT_AUTHORIZED)
        (var-set auto-adjustment-enabled (not (var-get auto-adjustment-enabled)))
        (ok (var-get auto-adjustment-enabled))
    )
)

(define-public (set-maintenance-mode (enabled bool))
    (begin
        (asserts! (is-authorized tx-sender) ERR_NOT_AUTHORIZED)
        (var-set maintenance-mode enabled)
        (ok enabled)
    )
)

;; read-only functions
(define-read-only (get-instrument-info (instrument-id uint))
    (map-get? registered-instruments { instrument-id: instrument-id })
)

(define-read-only (get-current-tuning (instrument-id uint))
    (match (map-get? registered-instruments { instrument-id: instrument-id })
        instrument-data (ok (get current-tuning instrument-data))
        ERR_INSTRUMENT_NOT_FOUND
    )
)

(define-read-only (get-tuning-schedule (schedule-id uint))
    (map-get? tuning-schedules { schedule-id: schedule-id })
)

(define-read-only (get-tuning-history (history-id uint))
    (map-get? tuning-history { history-id: history-id })
)

(define-read-only (get-performance-metrics (metric-id uint))
    (map-get? performance-metrics { metric-id: metric-id })
)

(define-read-only (get-environmental-compensation (compensation-id uint))
    (map-get? environmental-compensation { compensation-id: compensation-id })
)

(define-read-only (get-system-stats)
    {
        active-instruments: (var-get active-instruments-count),
        total-adjustments: (var-get total-adjustments-made),
        auto-adjustment-enabled: (var-get auto-adjustment-enabled),
        maintenance-mode: (var-get maintenance-mode),
        default-adjustment-rate: (var-get system-adjustment-rate)
    }
)

(define-read-only (calculate-recommended-adjustment 
    (instrument-id uint)
    (predicted-temp-change int)
    (predicted-humidity-change int)
    (predicted-pressure-change int)
)
    (match (map-get? registered-instruments { instrument-id: instrument-id })
        instrument-data (let (
            (environmental-impact (calculate-environmental-impact 
                predicted-temp-change
                predicted-humidity-change
                predicted-pressure-change
                (get instrument-type instrument-data)
            ))
        )
            (ok environmental-impact)
        )
        ERR_INSTRUMENT_NOT_FOUND
    )
)
