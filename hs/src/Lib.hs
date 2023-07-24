{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE InstanceSigs #-}
module Lib
    ( someFunc
    ) where
import Control.Applicative (Alternative ((<|>), empty))

data Seq a where
    SeqEmpty :: Seq a
    SeqInsert :: a -> Seq a -> Seq a
    -- SeqAppend :: Seq a -> a -> Seq a
    -- SeqConcat :: Seq a -> Seq a -> Seq a
    deriving (Eq, Show)

data Pattern where
  Var :: String -> Pattern
  Mut :: String -> Pattern
  Lit :: Object -> Pattern
  SeqP :: Seq Pattern -> Pattern
  deriving (Show)

data Object where
  Int :: Int -> Object
  String :: String -> Object
  SeqO :: Seq Object -> Object
  deriving (Eq, Show)

data Operation pattern
    = Nop pattern
    -- | Def String (Operation pattern)
    -- | Exe String
    | Get pattern
    | Set pattern
    | All (Operation pattern) (Operation pattern)
    | Any (Operation pattern) (Operation pattern)
    | One (Operation pattern) (Operation pattern)
    | New (Operation pattern)
    deriving (Show)

class StateM a where
    getObject :: a -> Object
    setObject :: Object -> a -> a
    getVar :: String -> a -> Maybe Object
    setVar :: String -> Object -> a -> a
    newBindings :: a -> a
    oldBindings :: a -> a

newtype State = State (Object, [[(String, Object)]])
    deriving (Show)

instance StateM State where
    getObject :: State -> Object
    getObject (State (o, _)) = o

    setObject :: Object -> State -> State
    setObject o (State (_, b)) = State (o, b)

    getVar :: String -> State -> Maybe Object
    getVar v (State (_, bs:_)) = lookup v bs
    getVar _ _ =  Nothing

    setVar :: String -> Object -> State -> State
    setVar v x (State (o, bs:bss)) = State (o, bs':bss)
        where bs' = (v, x):bs
    setVar v x (State (o, _)) = State (o, [[(v, x)]])

    newBindings :: State -> State
    newBindings (State (o, bss)) = State (o, []:bss)

    oldBindings :: State -> State
    oldBindings (State (o, _:bss)) = State (o, bss)
    oldBindings s = s

-- Depth First Find

newtype DFF a = DFF (Maybe a)
    deriving (Applicative, Functor, Monoid, Show)

instance Semigroup (DFF a) where
    (<>) :: DFF a -> DFF a -> DFF a
    DFF (Just a) <> _ = DFF (Just a)
    _ <> DFF (Just a) = DFF (Just a)
    _ <> _ = DFF Nothing

instance Alternative DFF where
    empty :: DFF a
    empty = DFF Nothing

    (<|>) :: DFF a -> DFF a -> DFF a
    DFF (Just a) <|> _ = DFF (Just a)
    _ <|> DFF (Just a) = DFF (Just a)
    _ <|> _ = DFF Nothing

instance Monad DFF where
    return :: a -> DFF a
    return = pure

    (>>=) :: DFF a -> (a -> DFF b) -> DFF b
    DFF (Just a) >>= f = f a
    DFF Nothing >>= _ = DFF Nothing

instance MonadFail DFF where
    fail :: String -> DFF a
    fail _ = DFF Nothing


-- Depth First Search

newtype DFS a = DFS [a]
    deriving (Applicative, Functor, Monad, Monoid, Semigroup, Show)

instance Alternative DFS where
    empty :: DFS a
    empty = DFS []

    (<|>) :: DFS a -> DFS a -> DFS a
    DFS [] <|> DFS xs = DFS xs
    DFS xs <|> _ = DFS xs

instance MonadFail DFS where
    fail :: String -> DFS a
    fail _ = DFS []
    

-- Evaluation

evalGet :: (StateM a, MonadFail m) => Pattern -> m a -> m a
evalGet (Lit o) m = setObject o <$> m
evalGet (Var v) m = do
    state <- m
    case getVar v state of
        Just o -> return $ setObject o state
        Nothing -> fail ""
evalGet (Mut v) m = do
    state <- m
    case getVar v state of
        Just o -> return $ setObject o state
        Nothing -> fail ""
evalGet (SeqP SeqEmpty) m = setObject (SeqO SeqEmpty) <$> m
evalGet (SeqP (SeqInsert phead SeqEmpty)) m = do
    state <- evalGet phead m
    let ohead = getObject state
    return $ setObject (SeqO (SeqInsert ohead SeqEmpty)) state
evalGet (SeqP (SeqInsert phead ptail)) m = do
    state1 <- evalGet phead m
    let ohead = getObject state1
    state2 <- evalGet (SeqP ptail) (return $ setObject (SeqO SeqEmpty) state1)
    case getObject state2 of
        SeqO otail -> return $ setObject (SeqO (SeqInsert ohead otail)) state2
        _ -> fail ""


evalSet :: (StateM a, MonadFail m) => Pattern -> m a -> m a
evalSet (Lit o) m = do
    state <- m
    if o == getObject state then
        return state
    else
        fail ""
evalSet (Var v) m = do
    state <- m
    let o1 = getObject state
    case getVar v state of
        Just o2 -> if o1 == o2 then return state else fail ""
        Nothing -> return (setVar v o1 state)
evalSet (Mut v) m = do
    state <- m
    return $ setVar v (getObject state) state
evalSet (SeqP SeqEmpty) m = do
    state <- m
    case getObject state of
        SeqO SeqEmpty -> return state
        _ -> fail ""
evalSet (SeqP (SeqInsert phead SeqEmpty)) m = do
    state <- m
    case getObject state of
        SeqO (SeqInsert ohead SeqEmpty) -> do
            state' <- evalSet phead (return $ setObject ohead state)
            return $ setObject (SeqO (SeqInsert ohead SeqEmpty)) state'
        _ -> fail ""
evalSet (SeqP (SeqInsert phead ptail)) m = do
    state1 <- m
    case getObject state1 of
        object@(SeqO (SeqInsert ohead otail)) -> do
            state2 <- evalSet phead (return $ setObject ohead state1)
            state3 <- evalSet (SeqP ptail) (return $ setObject (SeqO otail) state2)
            return $ setObject object state3
        _ -> fail ""

eval :: (StateM a, MonadFail m, Alternative m, Semigroup (m a)) => Operation Pattern -> m a -> m a
eval (Nop _) m = m
eval (Get p) m = evalGet p m
eval (Set p) m = evalSet p m
eval (One op1 op2) m = eval op1 m <|> eval op2 m
eval (Any op1 op2) m = eval op1 m <> eval op2 m
eval (All op1 op2) m = eval op1 m >>= (eval op2 . return)
eval (New op) m = m >>= eval op . return . newBindings <$> oldBindings

newState :: Object -> State
newState o = State (o, [[]])

newDFF :: Object -> DFF State
newDFF = pure . newState

newDFS :: Object -> DFS State
newDFS = pure . newState

example = eval op (newDFS $ Int 10)
    where
        op = All get10 (One setX setY)
        get10 = Get $ Lit (Int 10)
        setX = Set $ Var "X"
        setY = Set $ Var "Y"
        
-- coinsert :: Object -> [(Object, [Object])]
-- coinsert (List (x:xs)) = [(x, xs)]
-- coinsert _ = []

-- coappend :: Object -> [([Object], Object)]
-- coappend (List []) = []
-- coappend (List xs) = [(init xs, last xs)]
-- coappend _ = []


someFunc :: IO ()
someFunc = putStrLn "Hello"