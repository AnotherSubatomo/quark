
-- AnotherSubatomo/quark: Simplest atomic reactive state manager.
-- SPDX-License-Identifier: MPL-2.0

--!strict
--!optimize 2
--!native

--[=[
	Design Philosophy:
	* Closures are cheap; why not make state objects as that.
	* Passing an argument = setting, No argument = getting.
	  Hence, passing `nil` leaves the state unchanged, and
	  nil-initial states are illegal.
	* Simple type equality is provided as a default guard; if
	  you want stricter equality, write a custom guard function.
	* State is fully unopinionated and unowned; atoms are plain
	  closures with no lifecycle or graph management abstractions.
	* Updates propagate synchronously; no batching or scheduler.
	* Reactivity is push-based: updates propagate through
	  subscriptions, not lazily on access.
	* State subscriptions are non-eager by default and derived states
	  are static by default, unless specified otherwise.
	* Tables are treated as mutable by default. Since detecting
	  internal mutations without proxies or metatables adds
	  complexity (which we avoid), the default guard assumes all
	  table assignments are changes and will always notify subscribers.
	  If you mutate a table in-place, you are responsible for
	  calling the atom to signal update. If stricter or structural
	  equality is needed, provide a custom guard.
	* Derived atoms ignore set attempts by design; they are
	  read-only by convention, not enforcement.
	* Derived state equations are expected to be pure; re-entrancy
	  is guarded against, not supported as a feature.
	* Dependencies in dynamic derived states are tracked per
	  recomputation via `use`, allowing derived states to change
	  their dependency graph at runtime.
	* Update ordering is not globally coordinated; the system favors
	  simplicity over strict topological or glitch-free guarantees.
	
	* Hidden scheduling or magic batching will NEVER be implemented:
	  the library favors explicit, synchronous updates to maintain
	  clarity and simplicity. If your application feels the need for
	  a scheduler, it likely indicates a fundamental design flaw,
	  not a missing feature.
]=]

--[=[```luau
	local quark = require('./quark')
	local subscribe = quark.subscribe
	local derived = quark.derived
	local atom = quark.atom

	local applePrice = atom(1)
	local money = atom(20)
	local applesCanBuy = derived(function(use)
		return use(money) / use(applePrice)
	end)

	subscribe(applesCanBuy, function(amount: number)
		print(`You can buy {amount} apples with {money()} dollars.`)
	end, true)

	applePrice(2) --> "You can buy 10 apples with 20 dollars."
	money(100) --> "You can buy 50 apples with 100 dollars."
```]=]

export type collection<O> = {[O]: true}

export type callback<T> = (new: T) -> ()
export type guard<T> = (new: T, old: T) -> (boolean)

export type unsubscriber = () -> ()
export type callbacks<T> = collection<callback<T>>

export type atom<T> = (set: T?) -> (T)

export type use<T> = (atom<T>) -> (T)
export type equation<T> = (use<T>) -> (T)

export type computex<T> = {
	value: T,
	guard: guard<T>,
	callbacks: callbacks<T>,
	atoms_involved: collection<atom<any>>,
	unsubscribers: {unsubscriber},
	is_dynamic: boolean,
	is_running: boolean,
}

local ERR_TYPE_MISMATCH = "Invalid state transition: new value's type %q did not match the old %q."
local ERR_NIL_INITIAL = "nil-initial states are unhelpful, thus it is illegal to create."

local ATOM_CALLBACKS_MAP: {[atom<any>]: callbacks<any>} = {}
setmetatable(ATOM_CALLBACKS_MAP, { __mode = "k" })

local DEFAULT_GUARD = function<T>(new: T, old: T): (boolean)
	local new_type = typeof(new)
	local old_type = typeof(old)

	if new_type ~= old_type then
		error(string.format(ERR_TYPE_MISMATCH, new_type, old_type))
	end

	return typeof(new) == 'table' or old ~= new
end

local DEFAULT_DERIVED_GUARD = function<T>(new: T, old: T): (boolean)
	return old ~= new
end

local function atom<T>(initial: T, custom_guard: guard<T>?): (atom<T>)
	if initial == nil then
		error(ERR_NIL_INITIAL)
	end

	local value = initial
	local callbacks = {} :: callbacks<T>
	local guard = custom_guard or DEFAULT_GUARD :: guard<T>

	local function actual_atom(set: T?): (T)
		if set ~= nil then
			if guard(set, value) then
				value = set

				for callback in next, callbacks do
					callback(set)
				end
			end
		end
		return value
	end

	ATOM_CALLBACKS_MAP[actual_atom] = callbacks

	return actual_atom
end

local function subscribe<T>(atom: atom<T>, new_callback: callback<T>, eager: boolean?): (unsubscriber)
	local callbacks = ATOM_CALLBACKS_MAP[atom]
	
	if not callbacks then
		error 'Attempted to subscribe to a datatype that isn\'t an atomic state.'
	end

	local is_eager = eager == true

	if is_eager then
		new_callback(atom())
	end

	-- We don't inherently utilize `table.insert` nor `table.remove`
	-- because they make numerical indices unreliable
	callbacks[new_callback] = true
	
	return function (): ()
		callbacks[new_callback] = nil
	end
end

local function recompute<T>(equation: equation<T>, context: computex<T>, init: true?): ()
	if context.is_running then return end
	context.is_running = true

	local is_dynamic = context.is_dynamic
	local atoms_involved = context.atoms_involved
	local unsubscribers = context.unsubscribers

	if is_dynamic and not init then
		for _, unsubscriber in unsubscribers do
			unsubscriber()
		end

		table.clear(unsubscribers)
		table.clear(atoms_involved)
	end

	local record_atom_involved = is_dynamic or init

	local function use<U>(this_atom: atom<U>): (U)
		if record_atom_involved then atoms_involved[this_atom] = true end
		return this_atom()
	end

	local new_value = equation(use)

	if context.guard(new_value, context.value) then
		context.value = new_value
		for callback in next, context.callbacks do
			callback(new_value)
		end
	end

	if init or is_dynamic then
		for atom in next, atoms_involved do
			table.insert(unsubscribers, subscribe(atom, function ()
				recompute(equation, context)
			end))
		end
	end

	context.is_running = false
end

local function derived<T>(equation: equation<T>, dynamic: boolean?, custom_guard: guard<T>?): (atom<T>)
	local callbacks = {}
	local context: computex<T> = {
		value = (nil :: any) :: T,
		guard = custom_guard or DEFAULT_DERIVED_GUARD,
		callbacks = callbacks,
		atoms_involved = {},
		unsubscribers = {},
		is_dynamic = dynamic == true,
		is_running = false
	}

	recompute(equation, context, true)

	local function actual_atom(_: T?): (T)
		return context.value
	end

	ATOM_CALLBACKS_MAP[actual_atom] = callbacks

	return actual_atom
end

return {
	atom = atom;
	derived = derived;
	subscribe = subscribe;
}