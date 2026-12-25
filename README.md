# CommishKit

Pay partners for sales in your iPhone app.

A follower who goes straight to the App Store never opens a partner's link. So a
[Commish](https://commish.sh) partner also has a code. A customer types it in your app, and
CommishKit tells Commish who sent them. When that customer buys, Commish learns of the purchase
from RevenueCat and credits the partner.

A code changes no price and unlocks nothing.

- iPhone and iPad, iOS 15 or later
- Purchases through [RevenueCat](https://www.revenuecat.com)
- No other dependencies, no server code, and nothing to switch on in your Apple account

## Add it to your app

**1. Add the package.** In Xcode, choose File, then Add Package Dependencies, and enter:

```text
https://github.com/oftring-ventures/commish-swift
```

**2. Start Commish after RevenueCat**, with your app key and RevenueCat's customer ID.

```swift
import CommishKit
import RevenueCat

Purchases.configure(withAPIKey: "appl_…")
Commish.configure(appKey: "cm_app_…")
Commish.setCustomerID(Purchases.shared.appUserID)
```

Commish shows the app key when you set up a product that sells in an app. It isn't a secret: it
ships inside your app. One key and one build serve both Test and Live.

If customers sign in, name them again after RevenueCat's `logIn` and `logOut`. RevenueCat gives
them another ID then, and a purchase carries the new one.

```swift
_ = try await Purchases.shared.logIn(userID)
Commish.setCustomerID(Purchases.shared.appUserID)
```

**3. Add a field for a partner's code** where customers are before they buy: beside your prices,
on your first screen if the prices come later, and in settings.

```swift
Text("Have a partner code?")
CommishCodeField()
```

The field sends the code and says what became of it. It says "Code saved" only once Commish has
the code. It takes its accent colour, typeface, text size and light or dark look from your app,
and shows no Commish name. Before iOS 26, a `.font` you set around it also sizes the message under
the field. The words in it are in English.

Every field in your app shows the same code. If the connection was the problem, the code is sent
again by itself when that returns or the customer comes back to the app, also after they left the
screen. The code isn't written to the device: quitting the app loses one that is still to be sent,
and the field starts empty after a relaunch.

Use the field or `sendCode` for a customer, not both, because fields don't learn of codes sent with
`sendCode`.

To do something once a code is saved, pass a closure: `CommishCodeField { … }`. Never hold up a
purchase for a code.

A code belongs to the customer who was named when they pressed Apply, also when it is sent later.
Once you name another customer, the field stops saying that the code is saved. It keeps the text,
and sends it for the new customer only if they press Apply.

A code counts when it was saved **before** the purchase, and at most 30 days before it. In
Test, one that came later is matched too, so that you can try things in any order.

A code entered before somebody signs in still counts when their account is new and the ID
before it was RevenueCat's own anonymous one, because RevenueCat then joins both. In every
other case it doesn't, and they enter the code again.

[`Example`](Example) is a small app with all three, for iOS 17 or later. Put your two keys in
`Keys.swift` and run it. To run it on a device, choose your team and set your app's own bundle
ID.

### Draw your own field

If you'd rather build the field yourself, or your app uses UIKit alone, send the code with
`sendCode`:

```swift
do {
    switch try await Commish.sendCode(typed) {
    case .saved: message = "Code saved"
    case .unknownCode: message = "We don’t know that code. Check it and try again."
    }
} catch {
    // Not confirmed. Sending again is safe.
    message = "Couldn’t save the code. Try again."
}
```

Say that a code is saved only after `.saved`. [The errors](#when-a-code-isnt-saved) tell you when
trying again helps.

## Connect RevenueCat

Commish shows an address and a header value during setup. In RevenueCat, add a webhook with
them. Commish then learns of every purchase, renewal and refund by itself. Don't also report
those sales to Commish from your server.

## Test it

Commish gives you a test code on your offer's Test page.

1. Run your app on an **iPhone or iPad**, with the **same bundle ID** as your App Store app. A
   debug build under another ID can't finish the test. A simulator can't either: it saves your
   test code, but Apple vouches only for a real device.
2. Type your test code.
3. Buy with a [sandbox account](https://developer.apple.com/help/app-store-connect/test-in-app-purchases/create-a-sandbox-apple-account).
   No real money moves.

The Test page fills in as each step arrives. Connect RevenueCat and publish the offer in Test
first: until then every code is answered with `unknownCode`.

## When a code isn't saved

`CommishCodeField` tells the customer what they can do, and logs the reason for you under the
subsystem `sh.commish.CommishKit`.

`sendCode` throws a `CommishError`, or a `CancellationError` when its task is cancelled. Log
it: its description is meant for you, not for your customers.

| Error | What it means |
| --- | --- |
| `notConfigured` | `Commish.configure(appKey:)` wasn't called before the code was sent. |
| `customerIDMissing` | `Commish.setCustomerID(_:)` wasn't called, or got `nil`. |
| `invalidAppKey` | The app key isn't one Commish knows. Copy it again. |
| `invalidRequest` | The customer ID is longer than 255 characters or can't be stored. |
| `rateLimited` | Too many codes in a short time: `retryAfter` says how long to wait, when Commish says so. |
| `deviceLimit` | This device entered partners' codes for five customers in 30 days, which is the most Commish takes. Your test code never counts. |
| `deviceNotSupported` | A partner's Live code came from a simulator, a Mac or an app extension. Only the app itself on a real iPhone or iPad can send one. |
| `unavailable` | Commish or Apple's service couldn't be reached. Send the code again. |
| `attestationRefused` | Commish couldn't accept this device's proof, also after a second key. |

## Privacy

For each code CommishKit sends the code, your customer ID and a proof from Apple that the
request comes from your app on a real device. It doesn't track anyone, and it sends nothing
until a customer submits a code. Its privacy manifest declares a user ID and other data, both
linked to the user and used for app functionality.

## Coding agents

[`Guides/coding-agent.md`](Guides/coding-agent.md) has the same steps for an agent that works in
your project, with what to check and what to leave alone.

## License

MIT
