// clang -fobjc-arc tests/native_dialogs.m -framework AppKit -o "$TMPDIR/dialogs"
// Standalone AppKit fixture. No PSync process, files or system-wide input.
#import <objc/runtime.h>
#include "../mac.m"

static int choice,paused;
static NSString *key;
static BOOL popup(NSMenu *menu,SEL cmd,NSMenuItem *item,NSPoint point,NSView *view) {
    assert(!view && !item && menu.numberOfItems==5);
    assert([menu itemAtIndex:3].isSeparatorItem);
    assert([[menu itemWithTag:3].title hasPrefix:paused ? @"Resume" : @"Pause"]);
    if (choice) [menu performActionForItemAtIndex:[menu indexOfItemWithTag:choice]];
    return choice!=0;
}

static NSModalResponse (*runModal)(NSAlert *,SEL);
static NSModalResponse exercise(NSAlert *alert,SEL cmd) {
    assert(!ps_menu(0)); // nested presentation
    NSArray<NSButton *> *buttons=alert.buttons;
    assert(buttons.count==2);
    if (alert.accessoryView) {
        NSTextField *field=(NSTextField *)alert.accessoryView;
        assert([field.stringValue isEqual:@"Café"]);
        field.stringValue=@"  新名  ";
    } else {
        assert([alert.messageText containsString:@"Café"]);
        if ([buttons[1].title hasPrefix:@"Remove"]) {
            assert([alert.informativeText containsString:@"/source"]);
            assert([alert.informativeText containsString:@"existing backups"]);
            assert(buttons[1].hasDestructiveAction);
        }
        if ([buttons[1].title hasPrefix:@"Change"])
            assert([alert.informativeText containsString:@"/old\n/new"]);
    }
    if (!key) return buttons[choice].tag;
    NSTimer *timer=[NSTimer timerWithTimeInterval:0.05 repeats:NO block:^(NSTimer *t){
        NSWindow *w=alert.window;
        assert(NSApp.modalWindow==w);
        NSEvent *event=[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
            modifierFlags:0 timestamp:0 windowNumber:w.windowNumber context:nil
            characters:key charactersIgnoringModifiers:key isARepeat:NO keyCode:[key isEqual:@"\r"] ? 36 : 53];
        [NSApp sendEvent:event];
    }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSModalPanelRunLoopMode];
    return runModal(alert,cmd);
}

int main(void) {
    @autoreleasepool {
        alarm(10);
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        method_setImplementation(class_getInstanceMethod(NSMenu.class,
            @selector(popUpMenuPositioningItem:atLocation:inView:)),(IMP)popup);
        runModal=(void *)method_setImplementation(class_getInstanceMethod(NSAlert.class,
            @selector(runModal)),(IMP)exercise);
        for (paused=0;paused<2;paused++)
            for (choice=0;choice<=4;choice++) assert(ps_menu(paused)==choice);
        for (choice=0;choice<2;choice++) {
            assert(ps_confirm(0,"Café",5,"/source",7)==choice);
            assert(ps_confirm(1,"Café",5,NULL,0)==choice);
            assert(ps_confirm(2,"Café",5,"/old\n/new",9)==choice);
            char out[16]={0};
            assert(ps_rename("Café",5,out,sizeof out)==(choice ? 0 : 6));
            assert(!strcmp(out,choice ? "" : "新名"));
            out[0]='!';
            assert(ps_rename("Café",5,out,5)==(choice ? 0 : 6));
            assert(out[0]=='!');
        }
        assert(!ps_confirm(0,"Café",5,NULL,0));
        for (NSString *stroke in @[@"\r",@"\033"]) {
            key=stroke;
            assert(!ps_confirm(0,"Café",5,"/source",7));
        }
        puts("Native dialog checks passed");
    }
}
